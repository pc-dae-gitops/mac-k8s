package sources

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

// Alerts receives alert notifications on its webhook, POST /alerts, and its problems are the alerts firing now. It
// reads:
//   - Alertmanager and Grafana webhooks, {"alerts": [{"status", "labels", "annotations", "fingerprint", ...}]}
//   - Splunk alert webhooks, {"search_name", "results_link", "result": {...}}, Splunk sends no resolved notification,
//     so its alerts are resolved staleAfter after the last notification
//   - a generic alert, or a list of them, for New Relic workflows' webhook payload template and other backends:
//     {"id", "status": "firing" or "resolved", "title", "description", "severity", "labels": {...}}
//
// With a token, a request must have it, as a bearer token in the Authorization header or the token query parameter
type Alerts struct {
	cfg   config.Alerts
	token string
	now   func() time.Time

	mu       sync.Mutex
	firing   map[string]*alert
	received int
}

type alert struct {
	problem  problem.Problem
	expires  time.Time
	received time.Time
}

// NewAlerts makes the alerts source, token may be empty
func NewAlerts(cfg config.Alerts, token string) *Alerts {
	return &Alerts{cfg: cfg, token: token, now: time.Now, firing: map[string]*alert{}}
}

func (a *Alerts) Mode() string { return config.ModeAlerts }

func (a *Alerts) Status() map[string]any {
	a.mu.Lock()
	defer a.mu.Unlock()
	return map[string]any{"firing": len(a.firing), "notifications": a.received, "authenticated": a.token != ""}
}

// Poll returns the firing alerts, dropping those past their end
func (a *Alerts) Poll(context.Context) ([]problem.Problem, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := a.now()
	var out []problem.Problem
	for key, al := range a.firing {
		if now.After(al.expires) {
			delete(a.firing, key)
			continue
		}
		out = append(out, al.problem)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out, nil
}

// incoming is a notification's alert, in any of the formats
type incoming struct {
	// Alertmanager and Grafana
	Status       string            `json:"status"`
	Labels       map[string]string `json:"labels"`
	Annotations  map[string]string `json:"annotations"`
	Fingerprint  string            `json:"fingerprint"`
	StartsAt     time.Time         `json:"startsAt"`
	EndsAt       time.Time         `json:"endsAt"`
	GeneratorURL string            `json:"generatorURL"`
	// Generic
	ID          string `json:"id"`
	Title       string `json:"title"`
	Description string `json:"description"`
	Severity    string `json:"severity"`
	URL         string `json:"url"`
	// Splunk
	SearchName  string         `json:"search_name"`
	ResultsLink string         `json:"results_link"`
	Result      map[string]any `json:"result"`
}

type notification struct {
	Alerts   []incoming `json:"alerts"`
	Receiver string     `json:"receiver"`
	incoming
}

var resolvedStatuses = map[string]bool{"resolved": true, "closed": true, "ok": true, "inactive": true, "normal": true}

// ServeHTTP receives a notification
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
	alerts, err := parseNotification(body)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	a.receive(alerts)
	w.WriteHeader(http.StatusAccepted)
	fmt.Fprintf(w, "received %d alerts\n", len(alerts))
}

func parseNotification(body []byte) ([]incoming, error) {
	trimmed := strings.TrimSpace(string(body))
	if strings.HasPrefix(trimmed, "[") {
		var list []incoming
		if err := json.Unmarshal(body, &list); err != nil {
			return nil, fmt.Errorf("not an alert list: %v", err)
		}
		return list, nil
	}
	var n notification
	if err := json.Unmarshal(body, &n); err != nil {
		return nil, fmt.Errorf("not an alert notification: %v", err)
	}
	if n.Alerts != nil {
		return n.Alerts, nil
	}
	if n.ID == "" && n.Title == "" && n.SearchName == "" && len(n.Labels) == 0 {
		return nil, fmt.Errorf("no alerts, id, title, search_name or labels in the notification")
	}
	return []incoming{n.incoming}, nil
}

func (a *Alerts) receive(alerts []incoming) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := a.now()
	a.received++
	for _, in := range alerts {
		p := toProblem(in)
		if resolvedStatuses[strings.ToLower(in.Status)] {
			delete(a.firing, p.Key)
			continue
		}
		expires := now.Add(a.cfg.StaleAfter.Duration)
		// Alertmanager and Grafana set endsAt ahead while an alert fires, and resend before then. A past endsAt
		// on a firing alert is ignored, some senders set it to the zero time
		if in.EndsAt.After(now) {
			expires = in.EndsAt
		}
		a.firing[p.Key] = &alert{problem: p, expires: expires, received: now}
	}
}

func toProblem(in incoming) problem.Problem {
	labels := map[string]string{}
	for k, v := range in.Labels {
		labels[k] = v
	}
	ann := in.Annotations
	title := firstOf(in.Title, ann["summary"], ann["title"], in.SearchName, labels["alertname"], in.ID, "Alert")
	description := firstOf(in.Description, ann["description"], ann["message"])
	severity := strings.ToLower(firstOf(in.Severity, labels["severity"], "warning"))
	switch severity {
	case "critical", "warning", "info":
	case "error", "high", "page", "p1":
		severity = "critical"
	default:
		severity = "warning"
	}
	id := firstOf(in.Fingerprint, in.ID, in.SearchName)
	if id == "" {
		id = problem.LabelString(labels)
	}
	var d strings.Builder
	if description != "" {
		fmt.Fprintf(&d, "%s\n\n", truncate(description, 2000))
	}
	if len(labels) > 0 {
		fmt.Fprintf(&d, "Labels: `{%s}`\n\n", problem.LabelString(labels))
	}
	for _, k := range sortedKeys(ann) {
		if k != "summary" && k != "description" && k != "title" {
			fmt.Fprintf(&d, "- %s: %s\n", k, truncate(ann[k], 500))
		}
	}
	if len(in.Result) > 0 {
		b, _ := json.Marshal(in.Result)
		fmt.Fprintf(&d, "Result: `%s`\n\n", truncate(string(b), 1000))
	}
	if !in.StartsAt.IsZero() {
		fmt.Fprintf(&d, "Firing since %s\n\n", in.StartsAt.UTC().Format(time.RFC3339))
	}
	if link := firstOf(in.GeneratorURL, in.URL, in.ResultsLink); link != "" {
		fmt.Fprintf(&d, "Source: %s\n", link)
	}
	return problem.Problem{
		Key: problem.Key("alerts", id), Mode: config.ModeAlerts, Severity: severity,
		Title: truncate(title, 200), Details: strings.TrimSpace(d.String()), Labels: labels,
	}
}

func firstOf(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

func sortedKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}
