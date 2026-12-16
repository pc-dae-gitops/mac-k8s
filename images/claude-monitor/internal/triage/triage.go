// Package triage asks Claude, through the Claude Code CLI, what to do about a problem whose issue is due to be raised,
// updated or resolved: report it, defer it or skip it, and what to write. The response settings are guidance, Claude
// may report sooner, later or not at all, keep an issue open or leave it for humans only. Claude can look into the
// problem with read-only kubectl and flux commands, nothing else. Without Claude, Default gives the plain report.
package triage

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/tracker"
)

// Request is a due action for Claude to decide on
type Request struct {
	Kind tracker.Kind `json:"kind"`
	// A critical problem offered before its raise delay
	Early      bool             `json:"early,omitempty"`
	Cluster    string           `json:"cluster"`
	Repository string           `json:"repository"`
	Entry      tracker.Entry    `json:"entry"`
	Response   config.Effective `json:"response"`
	// The open issue's URL, for an update or resolve, and the comments on it so far, most recent last
	IssueURL string   `json:"issueURL,omitempty"`
	History  []string `json:"history,omitempty"`
	// The issue no longer has the agent's label, a human took it over
	HumanOnly bool `json:"humanOnly,omitempty"`
	// The other problems the monitor tracks, e.g. a node that is down explains its pods' problems
	Related []string `json:"related,omitempty"`
}

// The decisions
const (
	Report = "report"
	Defer  = "defer"
	Skip   = "skip"
)

// Decision is what to do
type Decision struct {
	// report, defer or skip
	Action string `json:"action"`
	// For defer, how long to wait, at most a day
	DeferMinutes int `json:"deferMinutes,omitempty"`
	// For a raise, the issue's title
	Title string `json:"title,omitempty"`
	// The issue's body, or the comment, Markdown
	Body string `json:"body,omitempty"`
	// For a resolve, close the issue
	Close bool `json:"close,omitempty"`
	// The issue needs a human, not the Claude agent: raise it without, or remove, the agent's label
	HumanOnly bool `json:"humanOnly,omitempty"`
	// Why, for the monitor's log
	Reason string `json:"reason,omitempty"`
}

// Triager decides what to do about a due action
type Triager interface {
	Triage(ctx context.Context, r Request) (Decision, error)
}

// Schema is the decision's JSON schema, for the Claude Code CLI's structured output
const Schema = `{"type":"object","additionalProperties":false,"required":["action","reason"],"properties":{` +
	`"action":{"type":"string","enum":["report","defer","skip"]},` +
	`"deferMinutes":{"type":"integer","minimum":1,"maximum":1440},` +
	`"title":{"type":"string"},"body":{"type":"string"},` +
	`"close":{"type":"boolean"},"humanOnly":{"type":"boolean"},"reason":{"type":"string"}}}`

// Claude triages with the Claude Code CLI
type Claude struct {
	Command      string
	Model        string
	MaxTurns     int
	Timeout      time.Duration
	Instructions string
	AllowedTools []string
	// The CLI's environment, Env() when nil
	Environ []string
}

// FromConfig makes the Claude triager from the configuration
func FromConfig(c config.Triage) *Claude {
	return &Claude{
		Command: c.Command, Model: c.Model, MaxTurns: c.MaxTurns, Timeout: c.Timeout.Duration,
		Instructions: c.Instructions, AllowedTools: c.AllowedTools,
	}
}

// envAllowed are the variables the CLI gets, the Claude credentials, the cluster connection, proxies and CAs. Not the
// monitor's others, so nothing Claude runs sees them
var envAllowed = regexp.MustCompile(`^(PATH|HOME|USER|LANG|LC_[A-Z]+|TZ|TMPDIR|CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY|` +
	`ANTHROPIC_BASE_URL|KUBERNETES_SERVICE_HOST|KUBERNETES_SERVICE_PORT|KUBECONFIG|NODE_EXTRA_CA_CERTS|SSL_CERT_FILE|` +
	`SSL_CERT_DIR|HTTPS?_PROXY|NO_PROXY|https?_proxy|no_proxy)=`)

// Env is the monitor's environment, only the variables the CLI needs
func Env() []string {
	var env []string
	for _, kv := range os.Environ() {
		if envAllowed.MatchString(kv) {
			env = append(env, kv)
		}
	}
	return append(env, "DISABLE_AUTOUPDATER=1", "DISABLE_TELEMETRY=1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1")
}

// Args are the CLI's arguments: print mode, structured output, only the Bash tool, and of it only the allowed commands
func (c *Claude) Args() []string {
	args := []string{
		"-p", "--output-format", "json", "--json-schema", Schema,
		"--model", c.Model, "--max-turns", fmt.Sprint(c.MaxTurns),
		"--tools", "Bash", "--permission-mode", "default", "--no-session-persistence", "--strict-mcp-config",
	}
	if len(c.AllowedTools) > 0 {
		args = append(args, "--allowedTools")
		args = append(args, c.AllowedTools...)
	}
	return args
}

// result is the CLI's JSON output
type result struct {
	Type             string          `json:"type"`
	Subtype          string          `json:"subtype"`
	IsError          bool            `json:"is_error"`
	Result           string          `json:"result"`
	StructuredOutput json.RawMessage `json:"structured_output"`
}

// Triage runs the CLI with the request's prompt on its standard input
func (c *Claude) Triage(ctx context.Context, r Request) (Decision, error) {
	ctx, cancel := context.WithTimeout(ctx, c.Timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, c.Command, c.Args()...)
	cmd.Env = c.Environ
	if cmd.Env == nil {
		cmd.Env = Env()
	}
	cmd.Dir = os.TempDir()
	cmd.Stdin = strings.NewReader(Prompt(r, c.Instructions))
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		return Decision{}, fmt.Errorf("%s: %w: %s", c.Command, err, tail(stderr.String()+stdout.String(), 500))
	}
	return Parse(stdout.Bytes())
}

func tail(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) > n {
		return s[len(s)-n:]
	}
	return s
}

var jsonObject = regexp.MustCompile(`(?s)\{.*\}`)

// Parse reads the CLI's JSON output: the structured output, else a JSON object in the result text
func Parse(out []byte) (Decision, error) {
	var res result
	if err := json.Unmarshal(bytes.TrimSpace(out), &res); err != nil {
		return Decision{}, fmt.Errorf("the Claude Code CLI's output isn't JSON: %s", tail(string(out), 300))
	}
	if res.IsError {
		return Decision{}, fmt.Errorf("the Claude Code CLI failed, %s: %s", res.Subtype, tail(res.Result, 300))
	}
	raw := []byte(res.StructuredOutput)
	if len(raw) == 0 || string(raw) == "null" {
		raw = []byte(jsonObject.FindString(res.Result))
	}
	var d Decision
	if err := json.Unmarshal(raw, &d); err != nil {
		return Decision{}, fmt.Errorf("Claude's decision isn't JSON: %s", tail(res.Result, 300))
	}
	return d, d.validate()
}

func (d *Decision) validate() error {
	switch d.Action {
	case Report, Skip:
	case Defer:
		if d.DeferMinutes < 0 || d.DeferMinutes > 1440 {
			return fmt.Errorf("deferMinutes must be 0 to 1440, not %d", d.DeferMinutes)
		}
	default:
		return fmt.Errorf("unknown action %q", d.Action)
	}
	return nil
}

// Disabled is the error for a disabled triage
var Disabled = errors.New("triage is disabled")

// Off is the triager when triage is disabled, every action gets the default decision
type Off struct{}

// Triage always fails with Disabled
func (Off) Triage(context.Context, Request) (Decision, error) { return Decision{}, Disabled }
