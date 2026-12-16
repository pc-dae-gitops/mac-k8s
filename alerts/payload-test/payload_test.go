// Renders the github-alerts contact point's custom payload, ../grafana/contact-point.yaml, with Grafana's own alerting
// library, the code Grafana's webhook notifier runs, and checks it is the repository_dispatch request GitHub expects.
// Writes each rendered request to $PAYLOAD_OUT/<case>.json when set, bin/ci-alert-issues.sh passes them to
// alert_issues.py's tests.
package payloadtest

import (
	"context"
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/go-kit/log"
	"github.com/grafana/alerting/images"
	"github.com/grafana/alerting/receivers"
	webhook "github.com/grafana/alerting/receivers/webhook/v1"
	"github.com/grafana/alerting/templates"
	"github.com/prometheus/alertmanager/notify"
	"github.com/prometheus/alertmanager/types"
	"github.com/prometheus/common/model"
	"gopkg.in/yaml.v3"
)

type provisioning struct {
	ContactPoints []struct {
		Receivers []struct {
			Type     string `yaml:"type"`
			Settings struct {
				URL     string            `yaml:"url"`
				Method  string            `yaml:"httpMethod"`
				Headers map[string]string `yaml:"headers"`
				Payload struct {
					Template string            `yaml:"template"`
					Vars     map[string]string `yaml:"vars"`
				} `yaml:"payload"`
			} `yaml:"settings"`
		} `yaml:"receivers"`
	} `yaml:"contactPoints"`
}

type dispatch struct {
	EventType     string `json:"event_type"`
	ClientPayload struct {
		Source   string `json:"source"`
		Repo     string `json:"repo"`
		Group    string `json:"group"`
		Receiver string `json:"receiver"`
		Status   string `json:"status"`
		Alerts   []struct {
			Status       string            `json:"status"`
			Fingerprint  string            `json:"fingerprint"`
			Labels       map[string]string `json:"labels"`
			Annotations  map[string]string `json:"annotations"`
			StartsAt     time.Time         `json:"startsAt"`
			GeneratorURL string            `json:"generatorURL"`
		} `json:"alerts"`
	} `json:"client_payload"`
}

func TestContactPointPayload(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "grafana", "contact-point.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var p provisioning
	if err := yaml.Unmarshal(raw, &p); err != nil {
		t.Fatal(err)
	}
	r := p.ContactPoints[0].Receivers[0]
	if r.Type != "webhook" || r.Settings.Payload.Template == "" {
		t.Fatalf("the first receiver isn't a webhook with a custom payload: %+v", r)
	}

	start := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	cases := []struct {
		name        string
		groupLabels model.LabelSet
		vars        map[string]string
		alerts      []*types.Alert
		wantRepo    string
		wantStatus  []string
	}{
		{
			name:        "firing",
			groupLabels: model.LabelSet{"alertname": "KubePodCrashLooping", "repo": "pc-dae-voters/voters"},
			alerts: []*types.Alert{{Alert: model.Alert{
				Labels: model.LabelSet{"alertname": "KubePodCrashLooping", "namespace": "voters",
					"pod": "voters-api-0", "repo": "pc-dae-voters/voters"},
				Annotations:  model.LabelSet{"summary": "Pod is crash looping", "description": "Restarted 5 times\nsee @someone"},
				StartsAt:     start,
				GeneratorURL: "https://grafana.example.com/alerting/grafana/abc/view",
			}}},
			wantRepo:   "pc-dae-voters/voters",
			wantStatus: []string{"firing"},
		},
		{
			name:        "resolved-default-repo",
			groupLabels: model.LabelSet{"alertname": "NodeNotReady"},
			alerts: []*types.Alert{
				{Alert: model.Alert{Labels: model.LabelSet{"alertname": "NodeNotReady", "node": "a"},
					StartsAt: start, EndsAt: start.Add(time.Minute)}},
				{Alert: model.Alert{Labels: model.LabelSet{"alertname": "NodeNotReady", "node": "b"},
					StartsAt: start, EndsAt: start.Add(time.Minute)}},
			},
			wantRepo:   "",
			wantStatus: []string{"resolved", "resolved"},
		},
		{
			name:        "vars-repo",
			groupLabels: model.LabelSet{"alertname": "DatasourceNoData"},
			vars:        map[string]string{"repo": "pc-dae-gitops/mac-k8s"},
			alerts: []*types.Alert{{Alert: model.Alert{Labels: model.LabelSet{"alertname": "DatasourceNoData"},
				StartsAt: start}}},
			wantRepo:   "pc-dae-gitops/mac-k8s",
			wantStatus: []string{"firing"},
		},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			tmpl := templates.ForTests(t)
			tmpl.ExternalURL, _ = url.Parse("https://grafana.example.com")
			vars := r.Settings.Payload.Vars
			if c.vars != nil {
				vars = c.vars
			}
			sender := receivers.MockNotificationService()
			n := webhook.New(webhook.Config{
				URL:          r.Settings.URL,
				HTTPMethod:   r.Settings.Method,
				ExtraHeaders: r.Settings.Headers,
				Payload:      webhook.CustomPayload{Template: r.Settings.Payload.Template, Vars: vars},
			}, receivers.Metadata{}, tmpl, sender, &images.UnavailableProvider{}, log.NewNopLogger(), 1)

			// The clock is after the resolved alerts' EndsAt and before the firing ones'
			for _, a := range c.alerts {
				if a.EndsAt.IsZero() {
					a.EndsAt = time.Now().Add(time.Hour)
				}
			}
			ctx := notify.WithGroupKey(context.Background(), "{}/{}:"+c.groupLabels.String())
			ctx = notify.WithGroupLabels(ctx, c.groupLabels)
			ctx = notify.WithReceiverName(ctx, "github-alerts")
			if ok, err := n.Notify(ctx, c.alerts...); err != nil || !ok {
				t.Fatalf("Notify: %v %v", ok, err)
			}
			body := sender.Webhook.Body
			var d dispatch
			if err := json.Unmarshal([]byte(body), &d); err != nil {
				t.Fatalf("the payload isn't JSON: %v\n%s", err, body)
			}
			var top map[string]json.RawMessage
			_ = json.Unmarshal([]byte(body), &top)
			if len(top) != 2 {
				t.Errorf("want only event_type and client_payload, got %d keys", len(top))
			}
			var cp map[string]json.RawMessage
			_ = json.Unmarshal(top["client_payload"], &cp)
			if len(cp) > 10 {
				t.Errorf("GitHub allows 10 top level client_payload properties, got %d", len(cp))
			}
			if d.EventType != "grafana-alert" || d.ClientPayload.Source != "grafana" {
				t.Errorf("event_type %q, source %q", d.EventType, d.ClientPayload.Source)
			}
			if d.ClientPayload.Repo != c.wantRepo {
				t.Errorf("repo %q, want %q", d.ClientPayload.Repo, c.wantRepo)
			}
			if d.ClientPayload.Group == "" || d.ClientPayload.Receiver != "github-alerts" {
				t.Errorf("group %q, receiver %q", d.ClientPayload.Group, d.ClientPayload.Receiver)
			}
			if len(d.ClientPayload.Alerts) != len(c.wantStatus) {
				t.Fatalf("%d alerts, want %d:\n%s", len(d.ClientPayload.Alerts), len(c.wantStatus), body)
			}
			for i, a := range d.ClientPayload.Alerts {
				if a.Status != c.wantStatus[i] || len(a.Fingerprint) != 16 || a.Labels["alertname"] == "" ||
					!a.StartsAt.Equal(start) {
					t.Errorf("alert %d: %+v", i, a)
				}
			}
			if out := os.Getenv("PAYLOAD_OUT"); out != "" {
				if err := os.WriteFile(filepath.Join(out, c.name+".json"), []byte(body), 0o644); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}
