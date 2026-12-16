package tracker

import (
	"testing"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

var t0 = time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)

func newTracker() *Tracker {
	return New(func(string) config.Effective {
		return config.Effective{RaiseDelay: time.Minute, PersistDelay: 5 * time.Minute, ClearDelay: time.Minute, CloseOnClear: true}
	})
}

func p(key, severity string) problem.Problem {
	return problem.Problem{Key: key, Severity: severity, Title: key}
}

func kinds(actions []Action) []string {
	var out []string
	for _, a := range actions {
		k := string(a.Kind)
		if a.Early {
			k += "-early"
		}
		out = append(out, k+":"+a.Entry.Problem.Key)
	}
	return out
}

func expect(t *testing.T, got []Action, want ...string) {
	t.Helper()
	g := kinds(got)
	if len(g) != len(want) {
		t.Fatalf("got %v, want %v", g, want)
	}
	for i := range g {
		if g[i] != want[i] {
			t.Fatalf("got %v, want %v", g, want)
		}
	}
}

func TestLifecycle(t *testing.T) {
	tr := newTracker()
	tr.Observe(t0, "k8s", []problem.Problem{p("a", "warning")})
	expect(t, tr.Actions(t0))
	expect(t, tr.Actions(t0.Add(59*time.Second)))
	tr.Observe(t0.Add(time.Minute), "k8s", []problem.Problem{p("a", "warning")})
	expect(t, tr.Actions(t0.Add(time.Minute)), "raise:a")
	tr.Raised("a", 7, t0.Add(time.Minute))

	// Persists: an update every persist delay
	tr.Observe(t0.Add(5*time.Minute), "k8s", []problem.Problem{p("a", "warning")})
	expect(t, tr.Actions(t0.Add(5*time.Minute)))
	expect(t, tr.Actions(t0.Add(6*time.Minute)), "update:a")
	tr.Updated("a", t0.Add(6*time.Minute))
	expect(t, tr.Actions(t0.Add(7*time.Minute)))

	// Gone, comes back within the clear delay, then goes for good
	tr.Observe(t0.Add(7*time.Minute), "k8s", nil)
	expect(t, tr.Actions(t0.Add(7*time.Minute+30*time.Second)))
	tr.Observe(t0.Add(7*time.Minute+40*time.Second), "k8s", []problem.Problem{p("a", "warning")})
	expect(t, tr.Actions(t0.Add(9*time.Minute)))
	tr.Observe(t0.Add(9*time.Minute), "k8s", nil)
	expect(t, tr.Actions(t0.Add(9*time.Minute+59*time.Second)))
	expect(t, tr.Actions(t0.Add(10*time.Minute)), "resolve:a")
	if e := tr.Snapshot()[0]; e.Issue != 7 || e.Reports != 2 {
		t.Errorf("unexpected entry %+v", e)
	}
	tr.Forget("a")
	if len(tr.Snapshot()) != 0 {
		t.Error("the problem should be forgotten")
	}
}

func TestPendingClearsBeforeRaise(t *testing.T) {
	tr := newTracker()
	tr.Observe(t0, "k8s", []problem.Problem{p("a", "warning")})
	tr.Observe(t0.Add(30*time.Second), "k8s", nil)
	expect(t, tr.Actions(t0.Add(2*time.Minute)))
	if len(tr.Snapshot()) != 0 {
		t.Error("a problem that clears before it is raised should be forgotten")
	}
}

func TestOtherModesUnaffected(t *testing.T) {
	tr := newTracker()
	tr.Observe(t0, "k8s", []problem.Problem{p("a", "warning")})
	tr.Observe(t0, "alerts", nil)
	expect(t, tr.Actions(t0.Add(time.Minute)), "raise:a")
}

func TestEarlyCritical(t *testing.T) {
	tr := newTracker()
	tr.Observe(t0, "k8s", []problem.Problem{p("crit", "critical"), p("warn", "warning")})
	expect(t, tr.Actions(t0), "raise-early:crit")
	tr.EarlyOffered("crit")
	tr.Defer("crit", t0.Add(time.Minute))
	expect(t, tr.Actions(t0.Add(30*time.Second)))
	// Resolves first, then the most severe
	expect(t, tr.Actions(t0.Add(time.Minute)), "raise:crit", "raise:warn")
}

func TestIgnoreAndDefer(t *testing.T) {
	tr := newTracker()
	tr.Observe(t0, "k8s", []problem.Problem{p("a", "warning"), p("b", "warning")})
	tr.Ignore("a")
	tr.Defer("b", t0.Add(10*time.Minute))
	expect(t, tr.Actions(t0.Add(5*time.Minute)))
	expect(t, tr.Actions(t0.Add(10*time.Minute)), "raise:b")
	// The ignored problem clears and comes back: it is new again
	tr.Observe(t0.Add(11*time.Minute), "k8s", []problem.Problem{p("b", "warning")})
	tr.Observe(t0.Add(12*time.Minute), "k8s", []problem.Problem{p("a", "warning"), p("b", "warning")})
	// The oldest first
	expect(t, tr.Actions(t0.Add(13*time.Minute)), "raise:b", "raise:a")
}

func TestSkippedUpdate(t *testing.T) {
	tr := newTracker()
	tr.Observe(t0, "k8s", []problem.Problem{p("a", "warning")})
	tr.Raised("a", 1, t0)
	expect(t, tr.Actions(t0.Add(5*time.Minute)), "update:a")
	tr.Skipped("a", t0.Add(5*time.Minute))
	expect(t, tr.Actions(t0.Add(9*time.Minute)))
	expect(t, tr.Actions(t0.Add(10*time.Minute)), "update:a")
}

func TestRestore(t *testing.T) {
	tr := newTracker()
	tr.Restore(t0, p("seen", "warning"), 3, t0.Add(-time.Hour), false)
	tr.Restore(t0, p("gone", "warning"), 4, t0.Add(-time.Hour), false)
	tr.Restore(t0, problem.Problem{Key: "inactive", Mode: "logs"}, 5, t0.Add(-time.Hour), true)
	tr.Restore(t0, p("seen", "critical"), 9, t0, false) // already tracked, ignored
	tr.Observe(t0, "", []problem.Problem{p("seen", "warning")})
	expect(t, tr.Actions(t0.Add(time.Minute)), "resolve:gone", "resolve:inactive", "update:seen")
	for _, e := range tr.Snapshot() {
		if e.Problem.Key == "seen" && e.Issue != 3 {
			t.Errorf("restore shouldn't replace a tracked problem: %+v", e)
		}
	}
}
