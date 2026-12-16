// Package config loads the Claude monitor's configuration, a YAML file, and works out each mode's response settings
// from the global ones and the mode's overrides.
package config

import (
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strings"
	"time"

	"sigs.k8s.io/yaml"
)

// The monitoring modes
const (
	ModeK8s     = "k8s"
	ModeMetrics = "metrics"
	ModeLogs    = "logs"
	ModeAlerts  = "alerts"
)

// AllModes is every mode, in the order the monitor polls them
var AllModes = []string{ModeK8s, ModeMetrics, ModeLogs, ModeAlerts}

// Duration is a time.Duration read from a Go duration string, e.g. 1m or 90s
type Duration struct{ time.Duration }

// UnmarshalJSON reads a duration string, sigs.k8s.io/yaml turns YAML into JSON first
func (d *Duration) UnmarshalJSON(b []byte) error {
	var s string
	if err := json.Unmarshal(b, &s); err != nil {
		return fmt.Errorf("duration must be a string, e.g. 1m: %s", string(b))
	}
	v, err := time.ParseDuration(s)
	if err != nil {
		return err
	}
	if v < 0 {
		return fmt.Errorf("duration can't be negative: %s", s)
	}
	d.Duration = v
	return nil
}

// MarshalJSON writes the duration as a string, for the status page
func (d Duration) MarshalJSON() ([]byte, error) { return json.Marshal(d.String()) }

// Response says how the monitor reports a problem. Unset fields take the global value. They are guidance for Claude's
// triage, which can report sooner, later, or not at all, see the triage package
type Response struct {
	// How long a problem must last before it is reported
	RaiseDelay *Duration `json:"raiseDelay,omitempty"`
	// How often a problem that persists is reported again, on the same issue
	PersistDelay *Duration `json:"persistDelay,omitempty"`
	// How long a problem must be gone before it is reported resolved
	ClearDelay *Duration `json:"clearDelay,omitempty"`
	// Close the issue when the problem is resolved
	CloseOnClear *bool `json:"closeOnClear,omitempty"`
}

// Effective is a Response with every field set
type Effective struct {
	RaiseDelay   time.Duration `json:"raiseDelay"`
	PersistDelay time.Duration `json:"persistDelay"`
	ClearDelay   time.Duration `json:"clearDelay"`
	CloseOnClear bool          `json:"closeOnClear"`
}

// Rule is a metrics or logs query whose results are problems, one per series it returns
type Rule struct {
	Name string `json:"name"`
	// A PromQL instant query for metrics, a LogQL metric query for logs. Each series it returns is a problem
	Query string `json:"query"`
	// The issue title, a Go template over the series' labels, e.g. "{{.namespace}}/{{.pod}} is restarting", and
	// .value, the series' value
	Title string `json:"title,omitempty"`
	// What the problem means and what to look at, given to Claude and put in the issue
	Description string `json:"description,omitempty"`
	Severity    string `json:"severity,omitempty"`
	// Logs only: a LogQL log query, a template like Title, whose latest lines are added to the problem as examples
	Sample string `json:"sample,omitempty"`
}

// K8s configures the k8s mode, which checks the cluster through the Kubernetes API
type K8s struct {
	Response Response `json:"response,omitempty"`
	// Only these namespaces, all if empty
	Namespaces []string `json:"namespaces,omitempty"`
	// Not these namespaces
	ExcludeNamespaces []string `json:"excludeNamespaces,omitempty"`
	// A pod with more restarts than this, whose last restart was within the poll interval's window, is a problem
	RestartThreshold int32 `json:"restartThreshold,omitempty"`
	// A pod pending for longer than this is a problem
	PendingAfter *Duration `json:"pendingAfter,omitempty"`
	// Check Flux Kustomizations and HelmReleases, if their CRDs are installed
	Flux *bool `json:"flux,omitempty"`
}

// Backend configures the metrics or logs mode's query backend
type Backend struct {
	Response Response `json:"response,omitempty"`
	// The backend's query URL, e.g. http://vmsingle-vm.victoria-metrics.svc:8428 or http://loki.loki.svc:3100. Found
	// from the cluster's Services when empty, see the sources package
	URL string `json:"url,omitempty"`
	// Use the backend even if no OpenTelemetry collectors are running
	IgnoreCollectors bool `json:"ignoreCollectors,omitempty"`
	// The rules, the defaults when empty
	Rules []Rule `json:"rules,omitempty"`
	// Request timeout
	Timeout *Duration `json:"timeout,omitempty"`
}

// Alerts configures the alerts mode, a webhook receiver for Alertmanager, Grafana, New Relic and Splunk alerts
type Alerts struct {
	Response Response `json:"response,omitempty"`
	// A firing alert with no endsAt that hasn't been sent again for this long is treated as resolved. For backends
	// that don't send resolved notifications, e.g. Splunk
	StaleAfter *Duration `json:"staleAfter,omitempty"`
}

// Triage configures Claude's triage of each report, with the Claude Code CLI
type Triage struct {
	Enabled *bool `json:"enabled,omitempty"`
	// The Claude Code CLI
	Command string `json:"command,omitempty"`
	Model   string `json:"model,omitempty"`
	// Limits on each triage
	MaxTurns int       `json:"maxTurns,omitempty"`
	Timeout  *Duration `json:"timeout,omitempty"`
	// Extra guidance for Claude, added to the prompt
	Instructions string `json:"instructions,omitempty"`
	// The read-only commands Claude may run to look into a problem
	AllowedTools []string `json:"allowedTools,omitempty"`
}

// GitHub configures the GitHub App the monitor raises issues with
type GitHub struct {
	APIURL string `json:"apiURL,omitempty"`
	// The App's ID or client ID, from GITHUB_APP_ID when empty
	AppID string `json:"appID,omitempty"`
	// The App's installation on the configuration repository, from GITHUB_APP_INSTALLATION_ID when empty, looked up
	// when that is empty too
	InstallationID string `json:"installationID,omitempty"`
	// The App's private key, a PEM file
	PrivateKeyFile string `json:"privateKeyFile,omitempty"`
}

// Config is the monitor's configuration
type Config struct {
	// The cluster's name, in the issues' titles and markers, from CLUSTER_NAME when empty
	ClusterName string `json:"clusterName,omitempty"`
	// owner/repo, the configuration repository the issues are raised on, from CONFIG_REPO when empty
	ConfigRepo string `json:"configRepo,omitempty"`
	// The Claude agent's label, its agent works on the issues with it
	IssueLabel string `json:"issueLabel,omitempty"`
	// The monitor's own label, on every issue it raises, it finds its issues by it
	MonitorLabel string `json:"monitorLabel,omitempty"`
	// The active modes
	Modes []string `json:"modes,omitempty"`
	// How often the sources are polled and the problems checked
	Interval *Duration `json:"interval,omitempty"`
	// At most this many open monitor issues for the cluster, new problems wait while there are more
	MaxOpenIssues int `json:"maxOpenIssues,omitempty"`
	// The HTTP listen address, for the alert webhooks, /healthz and /status
	Listen string `json:"listen,omitempty"`

	Response Response `json:"response,omitempty"`
	K8s      K8s      `json:"k8s,omitempty"`
	Metrics  Backend  `json:"metrics,omitempty"`
	Logs     Backend  `json:"logs,omitempty"`
	Alerts   Alerts   `json:"alerts,omitempty"`
	Triage   Triage   `json:"triage,omitempty"`
	GitHub   GitHub   `json:"github,omitempty"`
}

var repoRegexp = regexp.MustCompile(`^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$`)

func dur(d time.Duration) *Duration { return &Duration{d} }
func boolPtr(b bool) *bool          { return &b }

// Load reads the configuration file, if path isn't empty, applies the environment and defaults, and validates it
func Load(path string) (*Config, error) {
	c := &Config{}
	if path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		if err := yaml.UnmarshalStrict(b, c); err != nil {
			return nil, fmt.Errorf("%s: %w", path, err)
		}
	}
	c.applyEnv()
	c.Defaults()
	if err := c.Validate(); err != nil {
		return nil, err
	}
	return c, nil
}

func (c *Config) applyEnv() {
	setFromEnv(&c.ClusterName, "CLUSTER_NAME")
	setFromEnv(&c.ConfigRepo, "CONFIG_REPO")
	setFromEnv(&c.GitHub.AppID, "GITHUB_APP_ID")
	setFromEnv(&c.GitHub.InstallationID, "GITHUB_APP_INSTALLATION_ID")
}

func setFromEnv(field *string, name string) {
	if *field == "" {
		*field = strings.TrimSpace(os.Getenv(name))
	}
}

// Defaults fills in the unset settings
func (c *Config) Defaults() {
	if c.IssueLabel == "" {
		c.IssueLabel = "claude"
	}
	if c.MonitorLabel == "" {
		c.MonitorLabel = "claude-monitor"
	}
	if len(c.Modes) == 0 {
		c.Modes = []string{ModeAlerts}
	}
	if c.Interval == nil {
		c.Interval = dur(30 * time.Second)
	}
	if c.MaxOpenIssues == 0 {
		c.MaxOpenIssues = 10
	}
	if c.Listen == "" {
		c.Listen = ":8080"
	}
	if c.Response.RaiseDelay == nil {
		c.Response.RaiseDelay = dur(time.Minute)
	}
	if c.Response.PersistDelay == nil {
		c.Response.PersistDelay = dur(5 * time.Minute)
	}
	if c.Response.ClearDelay == nil {
		c.Response.ClearDelay = dur(time.Minute)
	}
	if c.Response.CloseOnClear == nil {
		c.Response.CloseOnClear = boolPtr(true)
	}
	if c.K8s.RestartThreshold == 0 {
		c.K8s.RestartThreshold = 3
	}
	if c.K8s.PendingAfter == nil {
		c.K8s.PendingAfter = dur(5 * time.Minute)
	}
	if c.K8s.Flux == nil {
		c.K8s.Flux = boolPtr(true)
	}
	if len(c.Metrics.Rules) == 0 {
		c.Metrics.Rules = DefaultMetricsRules()
	}
	if len(c.Logs.Rules) == 0 {
		c.Logs.Rules = DefaultLogsRules()
	}
	for _, b := range []*Backend{&c.Metrics, &c.Logs} {
		if b.Timeout == nil {
			b.Timeout = dur(30 * time.Second)
		}
		for i := range b.Rules {
			if b.Rules[i].Severity == "" {
				b.Rules[i].Severity = "warning"
			}
			if b.Rules[i].Title == "" {
				b.Rules[i].Title = b.Rules[i].Name
			}
		}
	}
	if c.Alerts.StaleAfter == nil {
		c.Alerts.StaleAfter = dur(24 * time.Hour)
	}
	if c.Triage.Enabled == nil {
		c.Triage.Enabled = boolPtr(true)
	}
	if c.Triage.Command == "" {
		c.Triage.Command = "claude"
	}
	if c.Triage.Model == "" {
		c.Triage.Model = "claude-opus-5-5"
	}
	if c.Triage.MaxTurns == 0 {
		c.Triage.MaxTurns = 15
	}
	if c.Triage.Timeout == nil {
		c.Triage.Timeout = dur(5 * time.Minute)
	}
	if len(c.Triage.AllowedTools) == 0 {
		c.Triage.AllowedTools = []string{
			"Bash(kubectl get:*)", "Bash(kubectl describe:*)", "Bash(kubectl logs:*)", "Bash(kubectl top:*)",
			"Bash(kubectl events:*)", "Bash(flux get:*)", "Bash(flux events:*)", "Bash(flux logs:*)",
		}
	}
	if c.GitHub.APIURL == "" {
		c.GitHub.APIURL = "https://api.github.com"
	}
	if c.GitHub.PrivateKeyFile == "" {
		c.GitHub.PrivateKeyFile = "/etc/claude-monitor/github/private-key"
	}
}

// Validate checks the configuration, after Defaults
func (c *Config) Validate() error {
	var errs []string
	if c.ClusterName == "" {
		errs = append(errs, "clusterName (or CLUSTER_NAME) is required")
	}
	if !repoRegexp.MatchString(c.ConfigRepo) {
		errs = append(errs, fmt.Sprintf("configRepo (or CONFIG_REPO) must be owner/repo, not %q", c.ConfigRepo))
	}
	for _, m := range c.Modes {
		if !slices.Contains(AllModes, m) {
			errs = append(errs, fmt.Sprintf("unknown mode %q, the modes are %s", m, strings.Join(AllModes, ", ")))
		}
	}
	if c.Interval.Duration < time.Second {
		errs = append(errs, "interval must be at least 1s")
	}
	if c.MaxOpenIssues < 0 {
		errs = append(errs, "maxOpenIssues can't be negative")
	}
	for name, b := range map[string]Backend{ModeMetrics: c.Metrics, ModeLogs: c.Logs} {
		seen := map[string]bool{}
		for _, r := range b.Rules {
			if r.Name == "" || r.Query == "" {
				errs = append(errs, fmt.Sprintf("%s rules need a name and a query", name))
			}
			if seen[r.Name] {
				errs = append(errs, fmt.Sprintf("%s rule %q is defined twice", name, r.Name))
			}
			seen[r.Name] = true
		}
	}
	if len(errs) > 0 {
		return fmt.Errorf("invalid configuration: %s", strings.Join(errs, "; "))
	}
	return nil
}

// Active is whether a mode is active
func (c *Config) Active(mode string) bool { return slices.Contains(c.Modes, mode) }

// ResponseFor is a mode's response settings: its overrides, else the global settings
func (c *Config) ResponseFor(mode string) Effective {
	var o Response
	switch mode {
	case ModeK8s:
		o = c.K8s.Response
	case ModeMetrics:
		o = c.Metrics.Response
	case ModeLogs:
		o = c.Logs.Response
	case ModeAlerts:
		o = c.Alerts.Response
	}
	g := c.Response
	e := Effective{
		RaiseDelay:   g.RaiseDelay.Duration,
		PersistDelay: g.PersistDelay.Duration,
		ClearDelay:   g.ClearDelay.Duration,
		CloseOnClear: *g.CloseOnClear,
	}
	if o.RaiseDelay != nil {
		e.RaiseDelay = o.RaiseDelay.Duration
	}
	if o.PersistDelay != nil {
		e.PersistDelay = o.PersistDelay.Duration
	}
	if o.ClearDelay != nil {
		e.ClearDelay = o.ClearDelay.Duration
	}
	if o.CloseOnClear != nil {
		e.CloseOnClear = *o.CloseOnClear
	}
	return e
}

// DefaultMetricsRules are the metrics rules used when none are configured. They use the kube-state-metrics and
// node-exporter metrics the otel collectors scrape, and the up metric of every scrape target
func DefaultMetricsRules() []Rule {
	return []Rule{
		{
			Name:        "container-restarts",
			Query:       `sum by (namespace, pod) (increase(kube_pod_container_status_restarts_total[15m])) > 3`,
			Title:       "Pod {{.namespace}}/{{.pod}} restarted {{.value}} times in 15 minutes",
			Description: "A pod's containers keep restarting, look at its events, its previous container's logs and its resources",
			Severity:    "warning",
		},
		{
			Name:        "scrape-target-down",
			Query:       `up == 0`,
			Title:       "Scrape target {{.job}} {{.instance}} is down",
			Description: "The otel collectors can't scrape a metrics endpoint, the service may be down or unreachable",
			Severity:    "warning",
		},
		{
			Name:        "node-filesystem-full",
			Query:       `(node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs"}) < 0.1`,
			Title:       "Filesystem {{.mountpoint}} on {{.instance}} is over 90% full",
			Description: "A node's filesystem is nearly full, pods may be evicted and images can't be pulled",
			Severity:    "critical",
		},
		{
			Name:        "node-high-cpu",
			Query:       `(1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m]))) > 0.9`,
			Title:       "Node {{.instance}} CPU is over 90% busy",
			Description: "A node's CPU has been nearly saturated for 5 minutes, workloads on it will be slow",
			Severity:    "warning",
		},
	}
}

// DefaultLogsRules are the logs rules used when none are configured. They use the labels Loki gives the logs the otel
// collectors send it over OTLP
func DefaultLogsRules() []Rule {
	return []Rule{
		{
			Name:        "error-logs",
			Query:       `sum by (k8s_namespace_name, service_name) (count_over_time({k8s_namespace_name=~".+"} |~ "(?i)(panic|fatal|exception|\\berror\\b)" [5m])) > 20`,
			Title:       "{{.service_name}} in {{.k8s_namespace_name}} logged {{.value}} errors in 5 minutes",
			Description: "A service is logging errors, find what they have in common and whether the service is failing",
			Severity:    "warning",
			Sample:      `{k8s_namespace_name="{{.k8s_namespace_name}}", service_name="{{.service_name}}"} |~ "(?i)(panic|fatal|exception|\\berror\\b)"`,
		},
	}
}
