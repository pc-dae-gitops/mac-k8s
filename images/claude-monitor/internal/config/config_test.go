package config

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func write(t *testing.T, content string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "config.yaml")
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestDefaults(t *testing.T) {
	c, err := Load(write(t, "clusterName: test\nconfigRepo: owner/repo\n"))
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Modes) != 1 || c.Modes[0] != ModeAlerts {
		t.Errorf("the default modes should be alerts only, got %v", c.Modes)
	}
	if c.IssueLabel != "claude" || c.MonitorLabel != "claude-monitor" || c.RepoLabel != "repo" ||
		c.OnResolved != OnResolvedClose || c.MaxOpenIssues != 10 {
		t.Errorf("unexpected defaults: %+v", c)
	}
	crit, warn, info := c.RouteFor(SeverityCritical), c.RouteFor(SeverityWarning), c.RouteFor(SeverityInfo)
	if !*crit.Raise || !*crit.Agent || !slices.Equal(crit.Labels, []string{"needs-human"}) {
		t.Errorf("critical goes to the agent and a human: %+v", crit)
	}
	if !*warn.Raise || !*warn.Agent || len(warn.Labels) != 0 {
		t.Errorf("warnings go to the agent only: %+v", warn)
	}
	if *info.Raise {
		t.Errorf("info alerts aren't raised: %+v", info)
	}
	if c.RouteFor("unknown").Raise != warn.Raise {
		t.Error("an unknown severity is routed as a warning")
	}
	if c.K8s.For.Duration != 5*time.Minute || c.K8s.KeepFiringFor.Duration != 5*time.Minute ||
		c.K8s.RepeatInterval.Duration != 4*time.Hour || c.K8s.Interval.Duration != 30*time.Second {
		t.Errorf("unexpected k8s timing: %+v", c.K8s)
	}
	if c.Watchdog.AlertName != "Watchdog" || c.Watchdog.Timeout.Duration != 0 {
		t.Errorf("the watchdog is off by default: %+v", c.Watchdog)
	}
}

func TestOverrides(t *testing.T) {
	c, err := Load(write(t, `
clusterName: test
configRepo: owner/repo
repositories: [other/app]
modes: [k8s, alerts]
onResolved: comment
routes:
  info:
    raise: true
  critical:
    labels: [urgent]
    assignees: [oncall]
k8s:
  for: 1m
  repeatInterval: 1h
watchdog:
  timeout: 30m
`))
	if err != nil {
		t.Fatal(err)
	}
	if !*c.RouteFor(SeverityInfo).Raise || *c.RouteFor(SeverityInfo).Agent {
		t.Errorf("info should be raised, not for the agent: %+v", c.RouteFor(SeverityInfo))
	}
	crit := c.RouteFor(SeverityCritical)
	if !*crit.Agent || !slices.Equal(crit.Labels, []string{"urgent"}) || !slices.Equal(crit.Assignees, []string{"oncall"}) {
		t.Errorf("unexpected critical route %+v", crit)
	}
	if c.K8s.For.Duration != time.Minute || c.K8s.RepeatInterval.Duration != time.Hour || c.K8s.KeepFiringFor.Duration != 5*time.Minute {
		t.Errorf("unexpected k8s timing: %+v", c.K8s)
	}
	if !c.Active(ModeK8s) || c.OnResolved != OnResolvedComment || c.Watchdog.Timeout.Duration != 30*time.Minute {
		t.Errorf("unexpected configuration: %+v", c)
	}
}

func TestRepository(t *testing.T) {
	c := &Config{ConfigRepo: "o/config", Repositories: []string{"o/voters", "x/app"}}
	for label, want := range map[string]struct {
		repo string
		ok   bool
	}{
		"":         {"o/config", true},
		"config":   {"o/config", true},
		"voters":   {"o/voters", true},
		"O/Voters": {"o/voters", true},
		"x/app":    {"x/app", true},
		"app":      {"o/app", false},
		"evil/x":   {"evil/x", false},
	} {
		repo, ok := c.Repository(label)
		if repo != want.repo || ok != want.ok {
			t.Errorf("Repository(%q) = %q, %v, want %q, %v", label, repo, ok, want.repo, want.ok)
		}
	}
}

func TestEnvironment(t *testing.T) {
	t.Setenv("CLUSTER_NAME", "from-env")
	t.Setenv("CONFIG_REPO", "org/config")
	t.Setenv("GITHUB_APP_ID", "123")
	c, err := Load(write(t, "modes: [k8s]\n"))
	if err != nil {
		t.Fatal(err)
	}
	if c.ClusterName != "from-env" || c.ConfigRepo != "org/config" || c.GitHub.AppID != "123" {
		t.Errorf("the environment wasn't used: %+v", c)
	}
}

func TestInvalid(t *testing.T) {
	cases := map[string]string{
		"no cluster":       "configRepo: owner/repo\n",
		"bad repo":         "clusterName: c\nconfigRepo: not-a-repo\n",
		"bad repositories": "clusterName: c\nconfigRepo: o/r\nrepositories: [nope]\n",
		"unknown mode":     "clusterName: c\nconfigRepo: o/r\nmodes: [metrics]\n",
		"unknown route":    "clusterName: c\nconfigRepo: o/r\nroutes:\n  urgent: {raise: true}\n",
		"bad onResolved":   "clusterName: c\nconfigRepo: o/r\nonResolved: delete\n",
		"bad duration":     "clusterName: c\nconfigRepo: o/r\nk8s:\n  for: soon\n",
		"negative":         "clusterName: c\nconfigRepo: o/r\nk8s:\n  for: -1m\n",
		"short repeat":     "clusterName: c\nconfigRepo: o/r\nk8s:\n  repeatInterval: 10s\n",
		"short watchdog":   "clusterName: c\nconfigRepo: o/r\nwatchdog:\n  timeout: 10s\n",
		"removed setting":  "clusterName: c\nconfigRepo: o/r\nresponse:\n  raiseDelay: 1m\n",
		"removed triage":   "clusterName: c\nconfigRepo: o/r\ntriage:\n  enabled: true\n",
	}
	for name, content := range cases {
		t.Run(name, func(t *testing.T) {
			t.Setenv("CLUSTER_NAME", "")
			t.Setenv("CONFIG_REPO", "")
			if _, err := Load(write(t, content)); err == nil {
				t.Errorf("expected an error for %s", strings.TrimSpace(content))
			}
		})
	}
}
