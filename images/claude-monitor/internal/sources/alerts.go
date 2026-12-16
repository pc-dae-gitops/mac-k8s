package sources

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

// Handler acts on an alert, the bridge raises, comments on or closes its issue. An error means it couldn't, the
// webhook then answers 503 so the sender tries again
type Handler func(ctx context.Context, a problem.Alert) error

// Alerts is the webhook, POST /alerts, the alerting stack sends its notifications to. It reads:
//   - Alertmanager and Grafana notifications, {"groupKey", "status", "alerts": [...], "commonLabels", ...}: one alert
//     group, one problem.Alert keyed on the group, so one issue per group, firing while any of its alerts fires
//   - a generic alert, or a list of them, for New Relic workflows' webhook payload template and other senders:
//     {"id", "status": "firing" or "resolved", "title", "description", "severity", "labels": {...}, "url"}
//   - Splunk alert webhooks, {"search_name", "results_link", "result": {...}}, which are always firing, Splunk sends
//     no resolved notification
//
// It has no rules, timing or state of its own: the senders' rules, for, group_wait and repeat_interval decide when it
// is called. With a token, a request must have it, as a bearer token in the Authorization header or the token query
// parameter
type Alerts struct {
	token  string
	handle Handler

	mu       sync.Mutex
	received int
	failed   int
	last     time.Time
}

// NewAlerts makes the webhook, token may be empty
func NewAlerts(token string, handle Handler) *Alerts {
	return &Alerts{token: token, handle: handle}
}

// Status describes the webhook, for the status page
func (a *Alerts) Status() map[string]any {
	a.mu.Lock()
	defer a.mu.Unlock()
	return map[string]any{"notifications": a.received, "failed": a.failed, "last": a.last, "authenticated": a.token != ""}
}

// alertmanagerAlert is one alert in an Alertmanager or Grafana notification
type alertmanagerAlert struct {
	Status       string            `json:"status"`
	Labels       map[string]string `json:"labels"`
	Annotations  map[string]string `json:"annotations"`
	StartsAt     time.Time         `json:"startsAt"`
	GeneratorURL string            `json:"generatorURL"`
}

// notification is a notification in any of the formats
type notification struct {
	// Alertmanager and Grafana
	GroupKey          string              `json:"groupKey"`
	Alerts            []alertmanagerAlert `json:"alerts"`
	GroupLabels       map[string]string   `json:"groupLabels"`
	CommonLabels      map[string]string   `json:"commonLabels"`
	CommonAnnotations map[string]string   `json:"commonAnnotations"`
	ExternalURL       string              `json:"externalURL"`
	// Alertmanager, Grafana and generic
	Status string `json:"status"`
	// Generic
	ID          string            `json:"id"`
	Title       string            `json:"title"`
	Description string            `json:"description"`
	Severity    string            `json:"severity"`
	Labels      map[string]string `json:"labels"`
	URL         string            `json:"url"`
	// Splunk
	SearchName  string         `json:"search_name"`
	ResultsLink string         `json:"results_link"`
	Result      map[string]any `json:"result"`
}

var resolvedStatuses = map[string]bool{"resolved": true, "closed": true, "ok": true, "inactive": true, "normal": true}

// ServeHTTP receives a notification and hands its alerts to the handler
func (a *Alerts) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST an alert notification", http.StatusMethodNotAllowed)
		return
	}
	if a.token != "" {
		got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if got == "" {
			got = r.URL.Query().Get("token")
		}
		if subtle.ConstantTimeCompare([]byte(got), []byte(a.token)) != 1 {
			http.Error(w, "unauthorised", http.StatusUnauthorized)
			return
		}
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		http.Error(w, "can't read the notification", http.StatusBadRequest)
		return
	}
	alerts, err := ParseNotification(body)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	a.mu.Lock()
	a.received++
	a.last = time.Now()
	a.mu.Unlock()
	for _, al := range alerts {
		if err := a.handle(r.Context(), al); err != nil {
			a.mu.Lock()
			a.failed++
			a.mu.Unlock()
			// The sender tries again, Alertmanager with backoff
			http.Error(w, fmt.Sprintf("can't act on the alert %s: %v", al.Key, err), http.StatusServiceUnavailable)
			return
		}
	}
	w.WriteHeader(http.StatusAccepted)
	fmt.Fprintf(w, "received %d alerts\n", len(alerts))
}

// ParseNotification reads a notification's alerts
func ParseNotification(body []byte) ([]problem.Alert, error) {
	trimmed := strings.TrimSpace(string(body))
	if strings.HasPrefix(trimmed, "[") {
		var list []notification
		if err := json.Unmarshal(body, &list); err != nil {
			return nil, fmt.Errorf("not an alert list: %v", err)
		}
		out := make([]problem.Alert, 0, len(list))
		for _, n := range list {
			if n.ID == "" && n.Title == "" {
				return nil, fmt.Errorf("an alert in the list has no id or title")
			}
			out = append(out, genericAlert(n))
		}
		return out, nil
	}
	var n notification
	if err := json.Unmarshal(body, &n); err != nil {
		return nil, fmt.Errorf("not an alert notification: %v", err)
	}
	switch {
	case n.Alerts != nil:
		if len(n.Alerts) == 0 {
			return nil, fmt.Errorf("the notification has no alerts")
		}
		return []problem.Alert{groupAlert(n)}, nil
	case n.SearchName != "":
		return []problem.Alert{splunkAlert(n)}, nil
	case n.ID != "" || n.Title != "":
		return []problem.Alert{genericAlert(n)}, nil
	}
	return nil, fmt.Errorf("no alerts, id, title or search_name in the notification")
}

// Severity maps a sender's severity or priority to critical, warning or info
func Severity(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "critical", "error", "high", "page", "p1", "p2":
		return config.SeverityCritical
	case "info", "informational", "low", "none", "p4", "p5":
		return config.SeverityInfo
	}
	return config.SeverityWarning
}

var severityRank = map[string]int{config.SeverityCritical: 0, config.SeverityWarning: 1, config.SeverityInfo: 2}

// groupAlert is an Alertmanager or Grafana alert group as one alert, keyed on the group key
func groupAlert(n notification) problem.Alert {
	var firing, resolved []alertmanagerAlert
	for _, al := range n.Alerts {
		if resolvedStatuses[strings.ToLower(al.Status)] {
			resolved = append(resolved, al)
		} else {
			firing = append(firing, al)
		}
	}
	isFiring := len(firing) > 0
	if n.Status != "" {
		isFiring = !resolvedStatuses[strings.ToLower(n.Status)]
	}
	// The group's severity: the common label, else the most severe firing alert's
	severity := ""
	if s := n.CommonLabels["severity"]; s != "" {
		severity = Severity(s)
	} else {
		for _, al := range n.Alerts {
			if s := Severity(al.Labels["severity"]); severity == "" || severityRank[s] < severityRank[severity] {
				severity = s
			}
		}
	}
	labels := map[string]string{}
	for k, v := range n.CommonLabels {
		labels[k] = v
	}
	for k, v := range n.GroupLabels {
		labels[k] = v
	}
	name := firstOf(labels["alertname"], "Alert")
	title := firstOf(n.CommonAnnotations["summary"], n.CommonAnnotations["title"])
	if title == "" {
		title = name
		if len(n.Alerts) > 1 {
			title = fmt.Sprintf("%s, %d alerts", name, len(n.Alerts))
		}
	}
	groupKey := firstOf(n.GroupKey, problem.LabelString(n.GroupLabels), name)

	var d strings.Builder
	if desc := firstOf(n.CommonAnnotations["description"], n.CommonAnnotations["message"]); desc != "" {
		fmt.Fprintf(&d, "%s\n\n", truncate(desc, 2000))
	}
	for _, k := range []string{"runbook_url", "dashboard_url"} {
		if v := n.CommonAnnotations[k]; v != "" {
			fmt.Fprintf(&d, "- %s: %s\n", k, v)
		}
	}
	fmt.Fprintf(&d, "\nAlert group `%s`, %d firing, %d resolved", truncate(groupKey, 300), len(firing), len(resolved))
	if len(n.GroupLabels) > 0 {
		fmt.Fprintf(&d, ", grouped by `{%s}`", problem.LabelString(n.GroupLabels))
	}
	d.WriteString(":\n\n")
	shown := 0
listing:
	for _, list := range [][]alertmanagerAlert{firing, resolved} {
		for _, al := range list {
			if shown == 20 {
				fmt.Fprintf(&d, "- and %d more\n", len(n.Alerts)-shown)
				break listing
			}
			shown++
			fmt.Fprintf(&d, "- **%s** `{%s}`", strings.ToLower(firstOf(al.Status, "firing")), truncate(problem.LabelString(al.Labels), 500))
			if s := firstOf(al.Annotations["summary"], al.Annotations["description"]); s != "" {
				fmt.Fprintf(&d, ": %s", truncate(s, 500))
			}
			if !al.StartsAt.IsZero() {
				fmt.Fprintf(&d, ", since %s", al.StartsAt.UTC().Format(time.RFC3339))
			}
			if al.GeneratorURL != "" {
				fmt.Fprintf(&d, ", [source](%s)", al.GeneratorURL)
			}
			d.WriteString("\n")
		}
	}
	if n.ExternalURL != "" {
		fmt.Fprintf(&d, "\nSent by %s\n", n.ExternalURL)
	}
	return problem.Alert{
		Key: problem.Key(config.ModeAlerts, hash(groupKey)), Source: config.ModeAlerts, Firing: isFiring,
		Severity: severity, Title: truncate(title, 200), Details: strings.TrimSpace(d.String()), Labels: labels,
	}
}

// genericAlert is a New Relic or other sender's alert, keyed on its id
func genericAlert(n notification) problem.Alert {
	labels := map[string]string{}
	for k, v := range n.Labels {
		labels[k] = v
	}
	id := firstOf(n.ID, n.Title)
	var d strings.Builder
	if n.Description != "" {
		fmt.Fprintf(&d, "%s\n\n", truncate(n.Description, 2000))
	}
	if len(labels) > 0 {
		fmt.Fprintf(&d, "Labels: `{%s}`\n\n", problem.LabelString(labels))
	}
	if n.URL != "" {
		fmt.Fprintf(&d, "Source: %s\n", n.URL)
	}
	return problem.Alert{
		Key: problem.Key(config.ModeAlerts, hash(id)), Source: config.ModeAlerts,
		Firing:   !resolvedStatuses[strings.ToLower(n.Status)],
		Severity: Severity(firstOf(n.Severity, labels["severity"])), Title: truncate(firstOf(n.Title, id), 200),
		Details: strings.TrimSpace(d.String()), Labels: labels,
	}
}

// splunkAlert is a Splunk alert, always firing, keyed on its search's name
func splunkAlert(n notification) problem.Alert {
	var d strings.Builder
	if len(n.Result) > 0 {
		b, _ := json.Marshal(n.Result)
		fmt.Fprintf(&d, "Result: `%s`\n\n", truncate(string(b), 1000))
	}
	if n.ResultsLink != "" {
		fmt.Fprintf(&d, "Results: %s\n", n.ResultsLink)
	}
	d.WriteString("\nSplunk doesn't send resolved notifications, close the issue when the problem has gone.")
	return problem.Alert{
		Key: problem.Key(config.ModeAlerts, hash(n.SearchName)), Source: config.ModeAlerts, Firing: true,
		Severity: config.SeverityWarning, Title: truncate(n.SearchName, 200), Details: strings.TrimSpace(d.String()),
		Labels: map[string]string{"alertname": n.SearchName},
	}
}

// hash is a short, stable token for an id, e.g. an Alertmanager group key, which has spaces, braces and quotes
func hash(id string) string {
	sum := sha256.Sum256([]byte(id))
	return hex.EncodeToString(sum[:8])
}

func firstOf(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}
