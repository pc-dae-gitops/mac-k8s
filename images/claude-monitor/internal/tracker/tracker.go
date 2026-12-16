// Package tracker follows each problem from when a source first sees it until it is resolved, and says when to raise,
// update and resolve its issue, from the mode's response settings: a problem is raised once it has lasted raiseDelay,
// reported again every persistDelay while it lasts, and resolved once it has been gone for clearDelay. A critical
// problem is offered for triage as soon as it is seen, so Claude can raise it straight away. The monitor triages each
// action with Claude, which can defer or skip it, and tells the tracker what it did.
package tracker

import (
	"sort"
	"sync"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

// State is where a problem is in its life
type State string

const (
	// Seen, not reported yet
	Pending State = "pending"
	// Reported, it has an issue
	Raised State = "raised"
	// Claude decided not to report it, it is forgotten when it clears
	Ignored State = "ignored"
)

// Kind is what to do about a problem
type Kind string

const (
	Raise   Kind = "raise"
	Update  Kind = "update"
	Resolve Kind = "resolve"
)

// Entry is a tracked problem
type Entry struct {
	Problem problem.Problem `json:"problem"`
	State   State           `json:"state"`
	// When the problem was first seen, and last seen
	FirstSeen time.Time `json:"firstSeen"`
	LastSeen  time.Time `json:"lastSeen"`
	// When it was last reported, raised or updated
	LastReport time.Time `json:"lastReport,omitempty"`
	// When the problem was first seen gone, zero while it is seen
	ClearedAt time.Time `json:"clearedAt,omitempty"`
	// Not acted on before this
	DeferUntil time.Time `json:"deferUntil,omitempty"`
	// The issue's number, once raised
	Issue int `json:"issue,omitempty"`
	// The number of reports on the issue, the raise and each update
	Reports int `json:"reports"`
	// A critical problem has been offered for triage early
	EarlyOffered bool `json:"earlyOffered,omitempty"`
}

// Action is something to do about a problem
type Action struct {
	Kind Kind
	// A raise offered before raiseDelay, for a critical problem
	Early    bool
	Entry    Entry
	Response config.Effective
}

// Tracker holds the problems. It is safe for concurrent use
type Tracker struct {
	mu          sync.Mutex
	entries     map[string]*Entry
	responseFor func(mode string) config.Effective
}

// New makes a tracker, responseFor gives each mode's response settings
func New(responseFor func(mode string) config.Effective) *Tracker {
	return &Tracker{entries: map[string]*Entry{}, responseFor: responseFor}
}

// Observe records the problems a mode's sources see now. The mode's tracked problems not among them are clearing.
// Don't call it for a mode whose sources couldn't be read, so their problems don't look resolved
func (t *Tracker) Observe(now time.Time, mode string, problems []problem.Problem) {
	t.mu.Lock()
	defer t.mu.Unlock()
	seen := map[string]bool{}
	for _, p := range problems {
		p.Mode = mode
		seen[p.Key] = true
		e, ok := t.entries[p.Key]
		if !ok {
			t.entries[p.Key] = &Entry{Problem: p, State: Pending, FirstSeen: now, LastSeen: now}
			continue
		}
		e.Problem = p
		e.LastSeen = now
		e.ClearedAt = time.Time{}
	}
	for key, e := range t.entries {
		if e.Problem.Mode != mode || seen[key] {
			continue
		}
		switch e.State {
		case Pending, Ignored:
			delete(t.entries, key)
		case Raised:
			if e.ClearedAt.IsZero() {
				e.ClearedAt = now
			}
		}
	}
}

// Restore tracks a problem raised before the monitor started, from its open issue, as last reported at lastReport. Its
// mode's next Observe clears it if its sources no longer see it. clearing starts the clear delay now, for a problem
// whose mode is no longer active, which nothing will observe
func (t *Tracker) Restore(now time.Time, p problem.Problem, issue int, lastReport time.Time, clearing bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if _, ok := t.entries[p.Key]; ok {
		return
	}
	e := &Entry{
		Problem: p, State: Raised, FirstSeen: lastReport, LastSeen: lastReport, LastReport: lastReport,
		Issue: issue, Reports: 1,
	}
	if clearing {
		e.ClearedAt = now
	}
	t.entries[p.Key] = e
}

var severityOrder = map[string]int{"critical": 0, "warning": 1, "info": 2}

// severityRank orders by severity, an unknown severity as a warning
func severityRank(s string) int {
	if r, ok := severityOrder[s]; ok {
		return r
	}
	return 1
}

var kindOrder = map[Kind]int{Resolve: 0, Update: 1, Raise: 2}

// Actions are what is due now: resolves first, then updates, then raises, the most severe and oldest first
func (t *Tracker) Actions(now time.Time) []Action {
	t.mu.Lock()
	defer t.mu.Unlock()
	var actions []Action
	for _, e := range t.entries {
		if now.Before(e.DeferUntil) {
			continue
		}
		r := t.responseFor(e.Problem.Mode)
		a := Action{Entry: *e, Response: r}
		switch e.State {
		case Pending:
			if now.Sub(e.FirstSeen) >= r.RaiseDelay {
				a.Kind = Raise
			} else if e.Problem.Severity == "critical" && !e.EarlyOffered {
				a.Kind = Raise
				a.Early = true
			} else {
				continue
			}
		case Raised:
			if e.ClearedAt.IsZero() {
				if now.Sub(e.LastReport) < r.PersistDelay {
					continue
				}
				a.Kind = Update
			} else {
				if now.Sub(e.ClearedAt) < r.ClearDelay {
					continue
				}
				a.Kind = Resolve
			}
		default:
			continue
		}
		actions = append(actions, a)
	}
	sort.Slice(actions, func(i, j int) bool {
		a, b := actions[i], actions[j]
		if kindOrder[a.Kind] != kindOrder[b.Kind] {
			return kindOrder[a.Kind] < kindOrder[b.Kind]
		}
		if severityRank(a.Entry.Problem.Severity) != severityRank(b.Entry.Problem.Severity) {
			return severityRank(a.Entry.Problem.Severity) < severityRank(b.Entry.Problem.Severity)
		}
		if !a.Entry.FirstSeen.Equal(b.Entry.FirstSeen) {
			return a.Entry.FirstSeen.Before(b.Entry.FirstSeen)
		}
		return a.Entry.Problem.Key < b.Entry.Problem.Key
	})
	return actions
}

func (t *Tracker) with(key string, f func(e *Entry)) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if e, ok := t.entries[key]; ok {
		f(e)
	}
}

// Raised records that the problem was reported on the issue
func (t *Tracker) Raised(key string, issue int, now time.Time) {
	t.with(key, func(e *Entry) {
		e.State = Raised
		e.Issue = issue
		e.LastReport = now
		e.Reports++
		e.DeferUntil = time.Time{}
	})
}

// Updated records that the problem was reported again
func (t *Tracker) Updated(key string, now time.Time) {
	t.with(key, func(e *Entry) {
		e.LastReport = now
		e.Reports++
		e.DeferUntil = time.Time{}
	})
}

// Skipped records that a persisting problem's update wasn't posted, the next is due a persist delay later
func (t *Tracker) Skipped(key string, now time.Time) {
	t.with(key, func(e *Entry) { e.LastReport = now })
}

// EarlyOffered records that a critical problem was offered for an early raise and not raised, it is offered again
// when its raise delay has passed
func (t *Tracker) EarlyOffered(key string) {
	t.with(key, func(e *Entry) { e.EarlyOffered = true })
}

// Defer holds the problem's next action until the given time
func (t *Tracker) Defer(key string, until time.Time) {
	t.with(key, func(e *Entry) { e.DeferUntil = until })
}

// Ignore stops a pending problem being reported until it clears and comes back
func (t *Tracker) Ignore(key string) {
	t.with(key, func(e *Entry) {
		if e.State == Pending {
			e.State = Ignored
		}
	})
}

// Forget stops tracking the problem, e.g. once it is resolved
func (t *Tracker) Forget(key string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	delete(t.entries, key)
}

// Snapshot is a copy of the tracked problems, sorted by key
func (t *Tracker) Snapshot() []Entry {
	t.mu.Lock()
	defer t.mu.Unlock()
	out := make([]Entry, 0, len(t.entries))
	for _, e := range t.entries {
		out = append(out, *e)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Problem.Key < out[j].Problem.Key })
	return out
}
