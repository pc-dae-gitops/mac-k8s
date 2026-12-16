// Package config loads the Claude monitor's configuration, a YAML file, applies its defaults and validates it.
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

// The monitor's sources
const (
	// Alerts sent to the webhook, the monitor's main source
	ModeAlerts = "alerts"
	// The Kubernetes API, the fallback for a cluster without an alerting stack
	ModeK8s = "k8s"
)

// AllModes is every mode
var AllModes = []string{ModeAlerts, ModeK8s}

// The severities, an alert's severity label, or its sender's priority, is mapped to one of them
const (
	SeverityCritical = "critical"
	SeverityWarning  = "warning"
	SeverityInfo     = "info"
)

// The OnResolved values
const (
	// Close the issue when its alert is resolved
	OnResolvedClose = "close"
	// Comment that it is resolved, and leave the issue open for the agent or a human to close
	OnResolvedComment = "comment"
)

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

// MarshalJSON writes the duration as a string, for the status page and -check
func (d Duration) MarshalJSON() ([]byte, error) { return json.Marshal(d.String()) }

// Route says what the monitor does with an alert of a severity
type Route struct {
	// Raise an issue for it. An alert that isn't raised is left to the alerting stack, e.g. info alerts, which a
	// scheduled review reads from the backends
	Raise *bool `json:"raise,omitempty"`
	// Give the issue the agent's label, issueLabel, so the Claude agent starts on it
	Agent *bool `json:"agent,omitempty"`
	// Extra labels for the issue, e.g. needs-human
	Labels []string `json:"labels,omitempty"`
	// People to assign the issue to, e.g. whoever is on call
	Assignees []string `json:"assignees,omitempty"`
}

// K8s configures the k8s mode, the fallback for clusters without an alerting stack: the monitor checks the cluster
// through the Kubernetes API and turns what it finds into alerts, with the same for, repeat and resolve timing an
// alert rule and Alertmanager would give them
type K8s struct {
	// How often the cluster is checked
	Interval *Duration `json:"interval,omitempty"`
	// How long a problem must last before it fires, like an alert rule's for
	For *Duration `json:"for,omitempty"`
	// How long a fired problem must be gone before it is resolved, like an alert rule's keep_firing_for
	KeepFiringFor *Duration `json:"keepFiringFor,omitempty"`
	// How often a problem that persists is reported again, like Alertmanager's repeat_interval
	RepeatInterval *Duration `json:"repeatInterval,omitempty"`
	// Only these namespaces, all if empty
	Namespaces []string `json:"namespaces,omitempty"`
	// Not these namespaces
	ExcludeNamespaces []string `json:"excludeNamespaces,omitempty"`
	// A pod with more restarts than this, whose last restart was in the last 15 minutes, is a problem
	RestartThreshold int32 `json:"restartThreshold,omitempty"`
	// A pod or volume claim pending for longer than this is a problem
	PendingAfter *Duration `json:"pendingAfter,omitempty"`
	// Check Flux Kustomizations, HelmReleases and sources, if their CRDs are installed
	Flux *bool `json:"flux,omitempty"`
}

// Watchdog configures the dead man's switch: the alerting stack sends an always firing alert, e.g. the
// kubernetes-mixin's Watchdog, and the monitor raises an issue when it stops arriving, because alerting itself has
// stopped
type Watchdog struct {
	// The always firing alert's alertname
	AlertName string `json:"alertName,omitempty"`
	// Raise an issue when the alert hasn't arrived for this long, 0 turns the watchdog off. Make it a few times
	// Alertmanager's repeat_interval for the watchdog's route
	Timeout *Duration `json:"timeout,omitempty"`
}

// GitHub configures the GitHub App the monitor raises issues with
type GitHub struct {
	APIURL string `json:"apiURL,omitempty"`
	// The App's ID or client ID, from GITHUB_APP_ID when empty
	AppID string `json:"appID,omitempty"`
	// The App's installation on the configuration repository's owner, from GITHUB_APP_INSTALLATION_ID when empty,
	// looked up when that is empty too. Other owners' installations are always looked up
	InstallationID string `json:"installationID,omitempty"`
	// The App's private key, a PEM file
	PrivateKeyFile string `json:"privateKeyFile,omitempty"`
}

// Config is the monitor's configuration
type Config struct {
	// The cluster's name, in the issues' titles and markers, from CLUSTER_NAME when empty
	ClusterName string `json:"clusterName,omitempty"`
	// owner/repo, the configuration repository, where issues are raised unless an alert's repoLabel says otherwise,
	// from CONFIG_REPO when empty
	ConfigRepo string `json:"configRepo,omitempty"`
	// The repositories, owner/repo, an alert's repoLabel may send its issue to, besides configRepo. The GitHub App
	// must be installed on them
	Repositories []string `json:"repositories,omitempty"`
	// The alert label naming the repository whose issue it is, owner/repo, or a repo of configRepo's owner, e.g.
	// voters for the application's alerts
	RepoLabel string `json:"repoLabel,omitempty"`
	// The Claude agent's label, its agent works on the issues with it
	IssueLabel string `json:"issueLabel,omitempty"`
	// The monitor's own label, on every issue it raises, it finds its issues by it
	MonitorLabel string `json:"monitorLabel,omitempty"`
	// The active modes
	Modes []string `json:"modes,omitempty"`
	// At most this many open monitor issues for the cluster, in each repository. An alert that would raise another is
	// raised when it is sent again, at Alertmanager's repeat_interval, if there is room then
	MaxOpenIssues int `json:"maxOpenIssues,omitempty"`
	// What to do with an issue when its alert is resolved, close or comment
	OnResolved string `json:"onResolved,omitempty"`
	// What to do with each severity's alerts: critical, warning and info
	Routes map[string]Route `json:"routes,omitempty"`
	// The HTTP listen address, for the alert webhook, /healthz and /status
	Listen string `json:"listen,omitempty"`

	K8s      K8s      `json:"k8s,omitempty"`
	Watchdog Watchdog `json:"watchdog,omitempty"`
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

// DefaultRoutes are the routes for severities that aren't configured: critical alerts go to the agent and a human,
// labelled needs-human, warnings to the agent only, and info alerts aren't raised
func DefaultRoutes() map[string]Route {
	return map[string]Route{
		SeverityCritical: {Raise: boolPtr(true), Agent: boolPtr(true), Labels: []string{"needs-human"}},
		SeverityWarning:  {Raise: boolPtr(true), Agent: boolPtr(true)},
		SeverityInfo:     {Raise: boolPtr(false), Agent: boolPtr(false)},
	}
}

// Defaults fills in the unset settings
func (c *Config) Defaults() {
	if c.RepoLabel == "" {
		c.RepoLabel = "repo"
	}
	if c.IssueLabel == "" {
		c.IssueLabel = "claude"
	}
	if c.MonitorLabel == "" {
		c.MonitorLabel = "claude-monitor"
	}
	if len(c.Modes) == 0 {
		c.Modes = []string{ModeAlerts}
	}
	if c.MaxOpenIssues == 0 {
		c.MaxOpenIssues = 10
	}
	if c.OnResolved == "" {
		c.OnResolved = OnResolvedClose
	}
	if c.Routes == nil {
		c.Routes = map[string]Route{}
	}
	for severity, def := range DefaultRoutes() {
		r := c.Routes[severity]
		if r.Raise == nil {
			r.Raise = def.Raise
		}
		if r.Agent == nil {
			r.Agent = def.Agent
		}
		if r.Labels == nil {
			r.Labels = def.Labels
		}
		c.Routes[severity] = r
	}
	if c.Listen == "" {
		c.Listen = ":8080"
	}
	if c.K8s.Interval == nil {
		c.K8s.Interval = dur(30 * time.Second)
	}
	if c.K8s.For == nil {
		c.K8s.For = dur(5 * time.Minute)
	}
	if c.K8s.KeepFiringFor == nil {
		c.K8s.KeepFiringFor = dur(5 * time.Minute)
	}
	if c.K8s.RepeatInterval == nil {
		c.K8s.RepeatInterval = dur(4 * time.Hour)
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
	if c.Watchdog.AlertName == "" {
		c.Watchdog.AlertName = "Watchdog"
	}
	if c.Watchdog.Timeout == nil {
		c.Watchdog.Timeout = dur(0)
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
	for _, r := range c.Repositories {
		if !repoRegexp.MatchString(r) {
			errs = append(errs, fmt.Sprintf("repositories must be owner/repo, not %q", r))
		}
	}
	for _, m := range c.Modes {
		if !slices.Contains(AllModes, m) {
			errs = append(errs, fmt.Sprintf("unknown mode %q, the modes are %s", m, strings.Join(AllModes, ", ")))
		}
	}
	for severity := range c.Routes {
		if !slices.Contains([]string{SeverityCritical, SeverityWarning, SeverityInfo}, severity) {
			errs = append(errs, fmt.Sprintf("unknown route %q, the routes are critical, warning and info", severity))
		}
	}
	if c.OnResolved != OnResolvedClose && c.OnResolved != OnResolvedComment {
		errs = append(errs, fmt.Sprintf("onResolved must be close or comment, not %q", c.OnResolved))
	}
	if c.K8s.Interval.Duration < time.Second {
		errs = append(errs, "k8s.interval must be at least 1s")
	}
	if c.K8s.RepeatInterval.Duration < time.Minute {
		errs = append(errs, "k8s.repeatInterval must be at least 1m")
	}
	if c.Watchdog.Timeout.Duration > 0 && c.Watchdog.Timeout.Duration < time.Minute {
		errs = append(errs, "watchdog.timeout must be 0, off, or at least 1m")
	}
	if c.MaxOpenIssues < 0 {
		errs = append(errs, "maxOpenIssues can't be negative")
	}
	if len(errs) > 0 {
		return fmt.Errorf("invalid configuration: %s", strings.Join(errs, "; "))
	}
	return nil
}

// Active is whether a mode is active
func (c *Config) Active(mode string) bool { return slices.Contains(c.Modes, mode) }

// RouteFor is the route for a severity, a warning's for an unknown one
func (c *Config) RouteFor(severity string) Route {
	if r, ok := c.Routes[severity]; ok {
		return r
	}
	return c.Routes[SeverityWarning]
}

// Repository is the repository for an alert's repoLabel value, owner/repo or a repo of configRepo's owner, and
// whether it may be used: configRepo, or one of repositories. Empty is configRepo
func (c *Config) Repository(label string) (string, bool) {
	label = strings.TrimSpace(label)
	if label == "" {
		return c.ConfigRepo, true
	}
	if !strings.Contains(label, "/") {
		owner, _, _ := strings.Cut(c.ConfigRepo, "/")
		label = owner + "/" + label
	}
	if strings.EqualFold(label, c.ConfigRepo) {
		return c.ConfigRepo, true
	}
	for _, r := range c.Repositories {
		if strings.EqualFold(label, r) {
			return r, true
		}
	}
	return label, false
}
