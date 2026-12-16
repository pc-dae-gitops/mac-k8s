package config

import (
	"os"
	"path/filepath"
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
	want := Effective{RaiseDelay: time.Minute, PersistDelay: 5 * time.Minute, ClearDelay: time.Minute, CloseOnClear: true}
	for _, m := range AllModes {
		if got := c.ResponseFor(m); got != want {
			t.Errorf("%s response: got %+v, want %+v", m, got, want)
		}
	}
	if c.IssueLabel != "claude" || c.MonitorLabel != "claude-monitor" || c.Triage.Model != "claude-opus-5-5" {
		t.Errorf("unexpected defaults: %+v", c)
	}
	if len(c.Metrics.Rules) == 0 || len(c.Logs.Rules) == 0 {
		t.Error("the default rules are missing")
	}
}

func TestOverrides(t *testing.T) {
	c, err := Load(write(t, `
clusterName: test
configRepo: owner/repo
modes: [k8s, metrics, logs, alerts]
response:
  raiseDelay: 2m
  closeOnClear: false
k8s:
  response:
    raiseDelay: 30s
    persistDelay: 10m
alerts:
  response:
    raiseDelay: 0s
    closeOnClear: true
`))
	if err != nil {
		t.Fatal(err)
	}
	cases := map[string]Effective{
		ModeK8s:     {30 * time.Second, 10 * time.Minute, time.Minute, false},
		ModeMetrics: {2 * time.Minute, 5 * time.Minute, time.Minute, false},
		ModeAlerts:  {0, 5 * time.Minute, time.Minute, true},
	}
	for mode, want := range cases {
		if got := c.ResponseFor(mode); got != want {
			t.Errorf("%s: got %+v, want %+v", mode, got, want)
		}
	}
	if !c.Active(ModeLogs) {
		t.Error("logs should be active")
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
		"no cluster":     "configRepo: owner/repo\n",
		"bad repo":       "clusterName: c\nconfigRepo: not-a-repo\n",
		"unknown mode":   "clusterName: c\nconfigRepo: o/r\nmodes: [traces]\n",
		"bad duration":   "clusterName: c\nconfigRepo: o/r\nresponse:\n  raiseDelay: soon\n",
		"negative":       "clusterName: c\nconfigRepo: o/r\nresponse:\n  raiseDelay: -1m\n",
		"unknown field":  "clusterName: c\nconfigRepo: o/r\nraiseDelay: 1m\n",
		"duplicate rule": "clusterName: c\nconfigRepo: o/r\nmetrics:\n  rules:\n  - {name: a, query: up}\n  - {name: a, query: up}\n",
		"rule no query":  "clusterName: c\nconfigRepo: o/r\nlogs:\n  rules:\n  - {name: a}\n",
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
