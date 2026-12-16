package fallback

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/bridge"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

var start = time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)

type fakePoller struct {
	problems []problem.Problem
	err      error
}

func (p *fakePoller) Poll(context.Context) ([]problem.Problem, error) { return p.problems, p.err }
func (p *fakePoller) Status() map[string]any                          { return map[string]any{} }

type harness struct {
	t      *testing.T
	f      *Fallback
	poller *fakePoller
	clock  time.Time
	sent   []problem.Alert
	err    error
}

func newHarness(t *testing.T) *harness {
	c := config.Config{}
	c.Defaults()
	// for 5m, keepFiringFor 5m, repeatInterval 4h
	h := &harness{t: t, poller: &fakePoller{}, clock: start}
	h.f = New(c.K8s, h.poller, func(_ context.Context, a problem.Alert) error {
		if h.err != nil {
			return h.err
		}
		h.sent = append(h.sent, a)
		return nil
	}, slog.New(slog.NewTextHandler(io.Discard, nil)))
	h.f.now = func() time.Time { return h.clock }
	return h
}

// tick moves the clock on by d, sets what the cluster has and ticks, and returns what was sent
func (h *harness) tick(d time.Duration, problems ...problem.Problem) []problem.Alert {
	h.clock = h.clock.Add(d)
	h.poller.problems = problems
	before := len(h.sent)
	h.f.Tick(context.Background())
	return h.sent[before:]
}

func p(key, severity string) problem.Problem {
	return problem.Problem{Key: key, Mode: "k8s", Severity: severity, Title: key, Details: "details"}
}

func expect(t *testing.T, got []problem.Alert, want ...string) {
	t.Helper()
	var keys []string
	for _, a := range got {
		s := "resolved "
		if a.Firing {
			s = "firing "
		}
		keys = append(keys, s+a.Key)
	}
	if len(keys) != len(want) {
		t.Fatalf("sent %v, want %v", keys, want)
	}
	for i := range want {
		if keys[i] != want[i] {
			t.Fatalf("sent %v, want %v", keys, want)
		}
	}
}

func TestForRepeatAndResolve(t *testing.T) {
	h := newHarness(t)
	crash := p("k8s/CrashLoopBackOff/a", "critical")
	expect(t, h.tick(0, crash))
	expect(t, h.tick(4*time.Minute, crash))
	got := h.tick(time.Minute, crash)
	expect(t, got, "firing k8s/CrashLoopBackOff/a")
	if got[0].Source != "k8s" || got[0].Severity != "critical" || got[0].Details != "details" {
		t.Errorf("unexpected alert %+v", got[0])
	}
	// Not again until the repeat interval
	expect(t, h.tick(time.Hour, crash))
	expect(t, h.tick(3*time.Hour, crash), "firing k8s/CrashLoopBackOff/a")
	// Gone: resolved after keepFiringFor, unless it comes back
	expect(t, h.tick(time.Minute))
	expect(t, h.tick(time.Minute, crash))
	expect(t, h.tick(time.Minute))
	expect(t, h.tick(4*time.Minute))
	got = h.tick(time.Minute)
	expect(t, got, "resolved k8s/CrashLoopBackOff/a")
	if len(h.f.Status()["problems"].([]Entry)) != 0 {
		t.Error("the resolved problem should be forgotten")
	}
}

func TestPendingClearsBeforeFor(t *testing.T) {
	h := newHarness(t)
	expect(t, h.tick(0, p("k8s/x", "warning")))
	expect(t, h.tick(2*time.Minute))
	expect(t, h.tick(10*time.Minute))
}

func TestFailedSendIsRetried(t *testing.T) {
	h := newHarness(t)
	x := p("k8s/x", "warning")
	h.tick(0, x)
	h.err = errors.New("GitHub is down")
	expect(t, h.tick(5*time.Minute, x))
	h.err = nil
	expect(t, h.tick(30*time.Second, x), "firing k8s/x")
}

func TestOrderAndFailingChecks(t *testing.T) {
	h := newHarness(t)
	h.tick(0, p("k8s/w", "warning"), p("k8s/c", "critical"))
	expect(t, h.tick(5*time.Minute, p("k8s/w", "warning"), p("k8s/c", "critical")), "firing k8s/c", "firing k8s/w")
	// The checks fail: the problems aren't resolved, and the third failure fires its own alert
	h.poller.err = errors.New("the API server is down")
	expect(t, h.tick(time.Minute))
	expect(t, h.tick(time.Minute))
	expect(t, h.tick(time.Minute))
	expect(t, h.tick(5*time.Minute), "firing monitor/k8s-failing")
	if h.f.Status()["error"] != "the API server is down" {
		t.Errorf("the status should show the error: %v", h.f.Status())
	}
	h.poller.err = nil
	expect(t, h.tick(time.Minute, p("k8s/w", "warning"), p("k8s/c", "critical")))
	expect(t, h.tick(5*time.Minute, p("k8s/w", "warning"), p("k8s/c", "critical")), "resolved monitor/k8s-failing")
}

func TestRestore(t *testing.T) {
	h := newHarness(t)
	h.f.Restore([]bridge.Restored{
		{Key: "k8s/gone", Source: "k8s", Title: "gone", UpdatedAt: start.Add(-time.Hour)},
		{Key: "k8s/still", Source: "k8s", Title: "still", UpdatedAt: start.Add(-time.Hour)},
	})
	expect(t, h.tick(0, p("k8s/still", "warning")))
	expect(t, h.tick(5*time.Minute, p("k8s/still", "warning")), "resolved k8s/gone")
	// The one still seen is sent again a repeat interval after its issue was last updated
	expect(t, h.tick(3*time.Hour, p("k8s/still", "warning")), "firing k8s/still")
	if !h.f.Healthy() {
		t.Error("it checked the cluster just now")
	}
}
