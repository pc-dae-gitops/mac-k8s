// Package sources has the monitor's problem sources, one per mode: the Kubernetes API (k8s), a Prometheus compatible
// metrics backend (metrics), Loki (logs) and alert webhooks (alerts), and works out which backends the cluster has.
package sources

import (
	"context"
	"errors"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

// Source finds a mode's problems
type Source interface {
	Mode() string
	// Poll returns the problems the source sees now. An error means it couldn't look, not that there are none
	Poll(ctx context.Context) ([]problem.Problem, error)
	// Status describes the source, e.g. the backend it found, for the status page
	Status() map[string]any
}

// ErrInactive is a source that has nothing to read, e.g. no metrics backend was found. Its problems are left as they
// are, not resolved
var ErrInactive = errors.New("inactive")

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}
