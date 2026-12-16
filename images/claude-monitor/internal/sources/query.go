package sources

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"text/template"
	"time"

	"k8s.io/client-go/kubernetes"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

// rediscoverEvery is how often a source that found no backend, or whose backend failed, looks again
const rediscoverEvery = 5 * time.Minute

// Query is the metrics or logs source: it runs its rules, instant queries, against the backend, a Prometheus compatible
// API for metrics, e.g. VictoriaMetrics, Mimir or Prometheus, or Loki for logs, and each series a rule returns is a
// problem. The backend is the configured URL, or a Service it finds, used only while OpenTelemetry collectors run,
// unless ignoreCollectors is set
type Query struct {
	mode       string
	cfg        config.Backend
	client     kubernetes.Interface
	http       *http.Client
	now        func() time.Time
	candidates []candidate
	queryPath  string

	mu         sync.Mutex
	url        string
	backend    string
	collectors string
	reason     string
	lastLook   time.Time
	titles     map[string]*template.Template
	samples    map[string]*template.Template
}

// NewMetrics makes the metrics source
func NewMetrics(cfg config.Backend, client kubernetes.Interface) (*Query, error) {
	return newQuery(config.ModeMetrics, cfg, client, metricsCandidates, "/api/v1/query")
}

// NewLogs makes the logs source
func NewLogs(cfg config.Backend, client kubernetes.Interface) (*Query, error) {
	return newQuery(config.ModeLogs, cfg, client, logsCandidates, "/loki/api/v1/query")
}

func newQuery(mode string, cfg config.Backend, client kubernetes.Interface, candidates []candidate, queryPath string) (*Query, error) {
	q := &Query{
		mode: mode, cfg: cfg, client: client, http: &http.Client{Timeout: cfg.Timeout.Duration}, now: time.Now,
		candidates: candidates, queryPath: queryPath,
		titles: map[string]*template.Template{}, samples: map[string]*template.Template{},
	}
	for _, r := range cfg.Rules {
		t, err := template.New(r.Name).Option("missingkey=zero").Parse(r.Title)
		if err != nil {
			return nil, fmt.Errorf("%s rule %s title: %w", mode, r.Name, err)
		}
		q.titles[r.Name] = t
		if r.Sample != "" {
			s, err := template.New(r.Name).Option("missingkey=zero").Parse(r.Sample)
			if err != nil {
				return nil, fmt.Errorf("%s rule %s sample: %w", mode, r.Name, err)
			}
			q.samples[r.Name] = s
		}
	}
	return q, nil
}

func (q *Query) Mode() string { return q.mode }

func (q *Query) Status() map[string]any {
	q.mu.Lock()
	defer q.mu.Unlock()
	return map[string]any{"url": q.url, "backend": q.backend, "collectors": q.collectors, "inactive": q.reason, "rules": len(q.cfg.Rules)}
}

// resolve finds the backend, the configured URL, else a Service, while collectors run
func (q *Query) resolve(ctx context.Context) (string, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.cfg.URL != "" {
		q.url, q.backend = strings.TrimSuffix(q.cfg.URL, "/"), "configured"
		return q.url, nil
	}
	if q.url != "" || q.now().Sub(q.lastLook) < rediscoverEvery {
		if q.url == "" {
			return "", fmt.Errorf("%w: %s", ErrInactive, q.reason)
		}
		return q.url, nil
	}
	q.lastLook = q.now()
	if !q.cfg.IgnoreCollectors {
		running, where, err := CollectorsRunning(ctx, q.client)
		if err != nil {
			return "", err
		}
		if !running {
			q.reason = "no OpenTelemetry collectors are running"
			return "", fmt.Errorf("%w: %s", ErrInactive, q.reason)
		}
		q.collectors = where
	}
	u, name, err := findBackend(ctx, q.client, q.candidates)
	if err != nil {
		return "", err
	}
	if u == "" {
		q.reason = fmt.Sprintf("no %s backend Service was found, set %s.url", q.mode, q.mode)
		return "", fmt.Errorf("%w: %s", ErrInactive, q.reason)
	}
	q.url, q.backend, q.reason = u, name, ""
	return u, nil
}

// forget drops a found backend that failed, so it is looked for again
func (q *Query) forget() {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.cfg.URL == "" {
		q.url = ""
	}
}

// series is an instant vector's series
type series struct {
	Metric map[string]string `json:"metric"`
	Value  []any             `json:"value"`
}

type queryResponse struct {
	Status string `json:"status"`
	Error  string `json:"error"`
	Data   struct {
		ResultType string          `json:"resultType"`
		Result     json.RawMessage `json:"result"`
	} `json:"data"`
}

func (q *Query) get(ctx context.Context, base, path string, params url.Values) (*queryResponse, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+path+"?"+params.Encode(), nil)
	if err != nil {
		return nil, err
	}
	resp, err := q.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 20<<20))
	if err != nil {
		return nil, err
	}
	var qr queryResponse
	if err := json.Unmarshal(b, &qr); err != nil || qr.Status != "success" {
		return nil, fmt.Errorf("%s %s: %d %s %s", q.mode, path, resp.StatusCode, qr.Error, truncate(string(bytes.TrimSpace(b)), 300))
	}
	return &qr, nil
}

// Poll runs the rules. A rule that fails is a problem itself, the others still run
func (q *Query) Poll(ctx context.Context) ([]problem.Problem, error) {
	base, err := q.resolve(ctx)
	if err != nil {
		return nil, err
	}
	var problems []problem.Problem
	failures := 0
	for _, r := range q.cfg.Rules {
		qr, err := q.get(ctx, base, q.queryPath, url.Values{"query": {r.Query}})
		if err == nil && qr.Data.ResultType != "vector" {
			err = fmt.Errorf("the query returned a %s, not a vector, use an instant query that returns series", qr.Data.ResultType)
		}
		var result []series
		if err == nil {
			err = json.Unmarshal(qr.Data.Result, &result)
		}
		if err != nil {
			failures++
			problems = append(problems, problem.Problem{
				Key: problem.Key(q.mode, "rule-failed", r.Name), Severity: "info",
				Title:   fmt.Sprintf("The Claude monitor's %s rule %s fails", q.mode, r.Name),
				Details: fmt.Sprintf("Query: `%s`\n\nError: %s", r.Query, truncate(err.Error(), 500)),
				Labels:  map[string]string{"rule": r.Name},
			})
			continue
		}
		for _, s := range result {
			problems = append(problems, q.problem(ctx, base, r, s))
		}
	}
	if failures > 0 && failures == len(q.cfg.Rules) {
		q.forget()
		return nil, fmt.Errorf("every %s rule failed, the backend %s may be down", q.mode, base)
	}
	return problems, nil
}

func (q *Query) problem(ctx context.Context, base string, r config.Rule, s series) problem.Problem {
	labels := map[string]string{}
	for k, v := range s.Metric {
		if k != "__name__" {
			labels[k] = v
		}
	}
	value := ""
	if len(s.Value) == 2 {
		value = fmt.Sprint(s.Value[1])
		if f, err := strconv.ParseFloat(value, 64); err == nil {
			value = strconv.FormatFloat(f, 'g', 4, 64)
		}
	}
	data := map[string]string{"value": value}
	for k, v := range labels {
		data[k] = v
	}
	var title bytes.Buffer
	if err := q.titles[r.Name].Execute(&title, data); err != nil {
		title.Reset()
		title.WriteString(r.Name)
	}
	var details strings.Builder
	if r.Description != "" {
		fmt.Fprintf(&details, "%s\n\n", r.Description)
	}
	fmt.Fprintf(&details, "Rule `%s`, value %s\n\nQuery: `%s`\n\nSeries: `{%s}`", r.Name, value, r.Query, problem.LabelString(labels))
	if lines := q.sample(ctx, base, r, data); len(lines) > 0 {
		fmt.Fprintf(&details, "\n\nLatest lines:\n```\n%s\n```", strings.Join(lines, "\n"))
	}
	return problem.Problem{
		Key:      problem.Key(q.mode, r.Name, problem.LabelString(labels)),
		Severity: r.Severity, Title: title.String(), Details: details.String(), Labels: labels,
	}
}

// sample is the latest lines of a logs rule's sample query, at most 5, nothing if it fails
func (q *Query) sample(ctx context.Context, base string, r config.Rule, data map[string]string) []string {
	t, ok := q.samples[r.Name]
	if !ok {
		return nil
	}
	var query bytes.Buffer
	if err := t.Execute(&query, data); err != nil {
		return nil
	}
	end := q.now()
	qr, err := q.get(ctx, base, "/loki/api/v1/query_range", url.Values{
		"query": {query.String()}, "limit": {"5"}, "direction": {"backward"},
		"start": {strconv.FormatInt(end.Add(-15*time.Minute).UnixNano(), 10)}, "end": {strconv.FormatInt(end.UnixNano(), 10)},
	})
	if err != nil || qr.Data.ResultType != "streams" {
		return nil
	}
	var streams []struct {
		Values [][]string `json:"values"`
	}
	if json.Unmarshal(qr.Data.Result, &streams) != nil {
		return nil
	}
	var lines []string
	for _, s := range streams {
		for _, v := range s.Values {
			if len(v) == 2 && len(lines) < 5 {
				lines = append(lines, strings.ReplaceAll(truncate(v[1], 400), "```", "'''"))
			}
		}
	}
	return lines
}
