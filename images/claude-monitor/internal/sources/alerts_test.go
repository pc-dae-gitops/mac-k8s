package sources

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

func alertsSource(token string) (*Alerts, *time.Time) {
	c := config.Config{}
	c.Defaults()
	a := NewAlerts(c.Alerts, token)
	clock := now
	a.now = func() time.Time { return clock }
	return a, &clock
}

func post(t *testing.T, a *Alerts, path, auth, body string) int {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
	if auth != "" {
		req.Header.Set("Authorization", auth)
	}
	rec := httptest.NewRecorder()
	a.ServeHTTP(rec, req)
	return rec.Code
}

const alertmanager = `{"receiver":"claude","status":"firing","alerts":[
 {"status":"firing","fingerprint":"abc","labels":{"alertname":"HighErrorRate","severity":"critical","service":"api"},
  "annotations":{"summary":"API error rate is 12%","description":"5xx responses","runbook_url":"https://example.com/rb"},
  "startsAt":"2026-12-16T11:50:00Z","endsAt":"2026-12-16T12:10:00Z","generatorURL":"https://grafana/alert"},
 {"status":"firing","fingerprint":"def","labels":{"alertname":"Watchdog"},"annotations":{},"endsAt":"0001-01-01T00:00:00Z"}]}`

func TestAlertmanager(t *testing.T) {
	a, clock := alertsSource("")
	if code := post(t, a, "/alerts", "", alertmanager); code != http.StatusAccepted {
		t.Fatalf("got %d", code)
	}
	problems, _ := a.Poll(context.Background())
	got := keys(problems)
	p := got["alerts/abc"]
	if p.Title != "API error rate is 12%" || p.Severity != "critical" || !strings.Contains(p.Details, "runbook_url: https://example.com/rb") ||
		!strings.Contains(p.Details, "https://grafana/alert") {
		t.Errorf("unexpected problem %+v", p)
	}
	if got["alerts/def"].Title != "Watchdog" || got["alerts/def"].Severity != "warning" {
		t.Errorf("unexpected problem %+v", got["alerts/def"])
	}
	// Past its endsAt without being sent again: gone, the other stays for staleAfter
	*clock = now.Add(11 * time.Minute)
	if problems, _ = a.Poll(context.Background()); len(problems) != 1 || problems[0].Key != "alerts/def" {
		t.Errorf("the alert past its endsAt should be gone: %+v", problems)
	}
	post(t, a, "/alerts", "", `{"alerts":[{"status":"resolved","fingerprint":"def","labels":{"alertname":"Watchdog"}}]}`)
	if problems, _ = a.Poll(context.Background()); len(problems) != 0 {
		t.Errorf("the resolved alert should be gone: %+v", problems)
	}
}

func TestGenericAndSplunk(t *testing.T) {
	a, clock := alertsSource("")
	post(t, a, "/alerts", "", `[{"id":"nr-1","status":"ACTIVATED","title":"Voters latency","severity":"HIGH","url":"https://one.newrelic.com/x"}]`)
	post(t, a, "/alerts", "", `{"search_name":"Errors in voters","results_link":"https://splunk/r","result":{"count":"12"}}`)
	got := keys(mustPoll(t, a))
	if p := got["alerts/nr-1"]; p.Severity != "critical" || p.Title != "Voters latency" {
		t.Errorf("unexpected New Relic problem %+v", p)
	}
	if p := got["alerts/Errors_in_voters"]; !strings.Contains(p.Details, `"count":"12"`) || !strings.Contains(p.Details, "https://splunk/r") {
		t.Errorf("unexpected Splunk problem %+v", p)
	}
	post(t, a, "/alerts", "", `{"id":"nr-1","status":"CLOSED","title":"Voters latency"}`)
	if _, ok := keys(mustPoll(t, a))["alerts/nr-1"]; ok {
		t.Error("the closed alert should be gone")
	}
	// Splunk never resolves, the alert goes staleAfter after the last notification
	*clock = now.Add(25 * time.Hour)
	if len(mustPoll(t, a)) != 0 {
		t.Error("the stale alert should be gone")
	}
}

func mustPoll(t *testing.T, a *Alerts) []problem.Problem {
	t.Helper()
	p, err := a.Poll(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestAlertsAuthAndBadRequests(t *testing.T) {
	a, _ := alertsSource("s3cret")
	if code := post(t, a, "/alerts", "", alertmanager); code != http.StatusUnauthorized {
		t.Errorf("no token: got %d", code)
	}
	if code := post(t, a, "/alerts", "Bearer wrong", alertmanager); code != http.StatusUnauthorized {
		t.Errorf("wrong token: got %d", code)
	}
	if code := post(t, a, "/alerts", "Bearer s3cret", alertmanager); code != http.StatusAccepted {
		t.Errorf("right token: got %d", code)
	}
	if code := post(t, a, "/alerts?token=s3cret", "", alertmanager); code != http.StatusAccepted {
		t.Errorf("token parameter: got %d", code)
	}
	for _, body := range []string{"not json", `{}`, `{"foo":"bar"}`, `[1,2]`} {
		if code := post(t, a, "/alerts", "Bearer s3cret", body); code != http.StatusBadRequest {
			t.Errorf("%s: got %d", body, code)
		}
	}
	rec := httptest.NewRecorder()
	a.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/alerts", nil))
	if rec.Code != http.StatusMethodNotAllowed {
		t.Errorf("GET: got %d", rec.Code)
	}
}
