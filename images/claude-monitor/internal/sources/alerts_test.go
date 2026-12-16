package sources

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

// received collects the alerts the webhook hands on, err makes the handler fail
type received struct {
	alerts []problem.Alert
	err    error
}

func (r *received) handle(_ context.Context, a problem.Alert) error {
	if r.err != nil {
		return r.err
	}
	r.alerts = append(r.alerts, a)
	return nil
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

const alertmanager = `{"receiver":"claude","status":"firing","groupKey":"{}/{repo=\"voters\"}:{alertname=\"HighErrorRate\"}",
 "groupLabels":{"alertname":"HighErrorRate"},"commonLabels":{"alertname":"HighErrorRate","repo":"voters"},
 "commonAnnotations":{"runbook_url":"https://example.com/rb"},"externalURL":"http://alertmanager:9093",
 "alerts":[
 {"status":"firing","labels":{"alertname":"HighErrorRate","severity":"critical","service":"api","repo":"voters"},
  "annotations":{"summary":"API error rate is 12%"},"startsAt":"2026-12-16T11:50:00Z","generatorURL":"https://vmalert/alert"},
 {"status":"resolved","labels":{"alertname":"HighErrorRate","severity":"warning","service":"web","repo":"voters"},
  "annotations":{"summary":"Web error rate is 3%"}}]}`

func TestAlertmanagerGroup(t *testing.T) {
	r := &received{}
	a := NewAlerts("", r.handle)
	if code := post(t, a, "/alerts", "", alertmanager); code != http.StatusAccepted {
		t.Fatalf("got %d", code)
	}
	if len(r.alerts) != 1 {
		t.Fatalf("one notification is one alert group, got %d alerts", len(r.alerts))
	}
	g := r.alerts[0]
	if !g.Firing || g.Source != "alerts" || !strings.HasPrefix(g.Key, "alerts/") || strings.ContainsAny(g.Key, " {}\"") {
		t.Errorf("unexpected group %+v", g)
	}
	// No common severity: the most severe alert's
	if g.Severity != "critical" || g.Title != "HighErrorRate, 2 alerts" || g.Labels["repo"] != "voters" {
		t.Errorf("unexpected group %+v", g)
	}
	for _, want := range []string{"runbook_url: https://example.com/rb", "1 firing, 1 resolved", "API error rate is 12%",
		"[source](https://vmalert/alert)", "Web error rate is 3%", "http://alertmanager:9093"} {
		if !strings.Contains(g.Details, want) {
			t.Errorf("the details don't have %q:\n%s", want, g.Details)
		}
	}

	// The same group resolved has the same key
	resolved := strings.Replace(alertmanager, `"status":"firing","groupKey"`, `"status":"resolved","groupKey"`, 1)
	post(t, a, "/alerts", "", resolved)
	if len(r.alerts) != 2 || r.alerts[1].Firing || r.alerts[1].Key != g.Key {
		t.Errorf("the resolved group should have the firing group's key: %+v", r.alerts)
	}
	// Another group has another key
	other := strings.Replace(alertmanager, `alertname=\"HighErrorRate\"}"`, `alertname=\"Other\"}"`, 1)
	post(t, a, "/alerts", "", other)
	if r.alerts[2].Key == g.Key {
		t.Error("another group key should be another alert")
	}
}

func TestGrafanaSingleAlert(t *testing.T) {
	r := &received{}
	a := NewAlerts("", r.handle)
	post(t, a, "/alerts", "", `{"status":"firing","groupKey":"g1","title":"[FIRING:1] DiskFull","message":"...",
	  "commonLabels":{"alertname":"DiskFull","severity":"info"},"commonAnnotations":{"summary":"Disk 95% full"},
	  "alerts":[{"status":"firing","labels":{"alertname":"DiskFull","severity":"info"}}]}`)
	if len(r.alerts) != 1 || r.alerts[0].Title != "Disk 95% full" || r.alerts[0].Severity != "info" {
		t.Errorf("unexpected alert %+v", r.alerts)
	}
}

func TestGenericAndSplunk(t *testing.T) {
	r := &received{}
	a := NewAlerts("", r.handle)
	post(t, a, "/alerts", "", `[{"id":"nr-1","status":"ACTIVATED","title":"Voters latency","severity":"HIGH","url":"https://one.newrelic.com/x"}]`)
	post(t, a, "/alerts", "", `{"id":"nr-1","status":"CLOSED","title":"Voters latency"}`)
	post(t, a, "/alerts", "", `{"search_name":"Errors in voters","results_link":"https://splunk/r","result":{"count":"12"}}`)
	if len(r.alerts) != 3 {
		t.Fatalf("expected 3 alerts, got %+v", r.alerts)
	}
	nr, closed, splunk := r.alerts[0], r.alerts[1], r.alerts[2]
	if !nr.Firing || nr.Severity != "critical" || nr.Title != "Voters latency" || !strings.Contains(nr.Details, "newrelic") {
		t.Errorf("unexpected New Relic alert %+v", nr)
	}
	if closed.Firing || closed.Key != nr.Key {
		t.Errorf("the closed New Relic alert should resolve the same key: %+v", closed)
	}
	if !splunk.Firing || !strings.Contains(splunk.Details, `"count":"12"`) || splunk.Labels["alertname"] != "Errors in voters" {
		t.Errorf("unexpected Splunk alert %+v", splunk)
	}
}

func TestSeverity(t *testing.T) {
	for in, want := range map[string]string{
		"critical": "critical", "HIGH": "critical", "page": "critical", "warning": "warning", "": "warning",
		"medium": "warning", "info": "info", "low": "info",
	} {
		if got := Severity(in); got != want {
			t.Errorf("Severity(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestAlertsAuthBadRequestsAndFailures(t *testing.T) {
	r := &received{}
	a := NewAlerts("s3cret", r.handle)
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
	for _, body := range []string{"not json", `{}`, `{"foo":"bar"}`, `[1,2]`, `[{"status":"firing"}]`, `{"alerts":[]}`} {
		if code := post(t, a, "/alerts", "Bearer s3cret", body); code != http.StatusBadRequest {
			t.Errorf("%s: got %d", body, code)
		}
	}
	rec := httptest.NewRecorder()
	a.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/alerts", nil))
	if rec.Code != http.StatusMethodNotAllowed {
		t.Errorf("GET: got %d", rec.Code)
	}
	// GitHub is down: the sender is told to try again
	r.err = errors.New("GitHub is down")
	if code := post(t, a, "/alerts", "Bearer s3cret", alertmanager); code != http.StatusServiceUnavailable {
		t.Errorf("a failing handler: got %d", code)
	}
	if st := a.Status(); st["failed"] != 1 || st["notifications"] != 3 {
		t.Errorf("unexpected status %v", st)
	}
}
