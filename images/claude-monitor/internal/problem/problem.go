// Package problem has the Problem type the monitor's sources report and its tracker follows
package problem

import (
	"fmt"
	"sort"
	"strings"
)

// Problem is something wrong in the cluster, as one of the sources sees it now
type Problem struct {
	// Stable while the problem lasts, e.g. k8s/CrashLoopBackOff/voters/Deployment/voters-api
	Key string `json:"key"`
	// The mode that found it, k8s, metrics, logs or alerts
	Mode string `json:"mode"`
	// critical, warning or info
	Severity string `json:"severity"`
	Title    string `json:"title"`
	// What the source sees now, Markdown
	Details string `json:"details"`
	// The affected resource and other labels, e.g. namespace, kind and name
	Labels map[string]string `json:"labels,omitempty"`
}

// LabelString is the problem's labels, sorted, as k=v pairs
func (p Problem) LabelString() string { return LabelString(p.Labels) }

// LabelString is labels sorted, as k=v pairs separated by commas
func LabelString(labels map[string]string) string {
	keys := make([]string, 0, len(labels))
	for k := range labels {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, fmt.Sprintf("%s=%s", k, labels[k]))
	}
	return strings.Join(parts, ",")
}

// Key joins parts into a problem key, the parts' slashes and spaces replaced, so a key is one token
func Key(parts ...string) string {
	r := strings.NewReplacer("/", "_", " ", "_", "\n", "_", "-->", "__")
	clean := make([]string, len(parts))
	for i, p := range parts {
		clean[i] = r.Replace(p)
	}
	return strings.Join(clean, "/")
}

// Alert is a problem firing, or resolved, as the monitor's bridge receives it: an alert group from Alertmanager or
// Grafana, an alert from another sender, or a problem the k8s fallback found. The bridge raises, comments on and
// closes its issue
type Alert struct {
	// Stable for the alert group, e.g. alerts/3f2a... for an Alertmanager group key, k8s/CrashLoopBackOff/...
	Key string `json:"key"`
	// alerts, k8s or monitor
	Source string `json:"source"`
	Firing bool   `json:"firing"`
	// critical, warning or info
	Severity string `json:"severity"`
	Title    string `json:"title"`
	// What the sender says now, Markdown
	Details string `json:"details"`
	// The group's common labels, e.g. alertname, severity and the repo label that routes the issue
	Labels map[string]string `json:"labels,omitempty"`
}
