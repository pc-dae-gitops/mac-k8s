package sources

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
)

func backend(rules []config.Rule, url string) config.Backend {
	c := config.Config{Metrics: config.Backend{Rules: rules, URL: url}}
	c.Defaults()
	return c.Metrics
}

func TestMetrics(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/query" {
			http.NotFound(w, r)
			return
		}
		switch r.URL.Query().Get("query") {
		case "restarts":
			fmt.Fprint(w, `{"status":"success","data":{"resultType":"vector","result":[
				{"metric":{"__name__":"x","namespace":"voters","pod":"api-1"},"value":[1700000000,"4.000001"]},
				{"metric":{"namespace":"voters","pod":"api-2"},"value":[1700000000,"7"]}]}}`)
		case "none":
			fmt.Fprint(w, `{"status":"success","data":{"resultType":"vector","result":[]}}`)
		case "matrix":
			fmt.Fprint(w, `{"status":"success","data":{"resultType":"matrix","result":[]}}`)
		default:
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprint(w, `{"status":"error","error":"parse error"}`)
		}
	}))
	defer srv.Close()
	q, err := NewMetrics(backend([]config.Rule{
		{Name: "restarts", Query: "restarts", Title: "{{.namespace}}/{{.pod}} restarted {{.value}} times", Severity: "critical"},
		{Name: "none", Query: "none"},
		{Name: "broken", Query: "broken"},
		{Name: "matrix", Query: "matrix"},
	}, srv.URL+"/"), fake.NewClientset())
	if err != nil {
		t.Fatal(err)
	}
	problems, err := q.Poll(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	got := keys(problems)
	p, ok := got["metrics/restarts/namespace=voters,pod=api-1"]
	if !ok || p.Title != "voters/api-1 restarted 4 times" || p.Severity != "critical" || p.Labels["__name__"] != "" {
		t.Errorf("unexpected problem %+v", p)
	}
	if _, ok := got["metrics/restarts/namespace=voters,pod=api-2"]; !ok {
		t.Error("each series should be a problem")
	}
	if p := got["metrics/rule-failed/broken"]; p.Severity != "info" || !strings.Contains(p.Details, "parse error") {
		t.Errorf("a failing rule should be a problem: %+v", p)
	}
	if p := got["metrics/rule-failed/matrix"]; !strings.Contains(p.Details, "not a vector") {
		t.Errorf("a range query should be a problem: %+v", p)
	}
	if len(got) != 4 {
		t.Errorf("got %d problems: %v", len(got), got)
	}
}

func TestMetricsBackendDown(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "unavailable", http.StatusServiceUnavailable)
	}))
	defer srv.Close()
	q, _ := NewMetrics(backend([]config.Rule{{Name: "a", Query: "up"}}, srv.URL), fake.NewClientset())
	if _, err := q.Poll(context.Background()); err == nil || errors.Is(err, ErrInactive) {
		t.Errorf("a backend that fails every rule is an error: %v", err)
	}
}

func TestLogsSample(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/loki/api/v1/query":
			fmt.Fprint(w, `{"status":"success","data":{"resultType":"vector","result":[
				{"metric":{"k8s_namespace_name":"voters","service_name":"api"},"value":[1700000000,"42"]}]}}`)
		case "/loki/api/v1/query_range":
			if !strings.Contains(r.URL.Query().Get("query"), `service_name="api"`) || r.URL.Query().Get("limit") != "5" {
				t.Errorf("unexpected sample query %s", r.URL.RawQuery)
			}
			fmt.Fprint(w, `{"status":"success","data":{"resultType":"streams","result":[
				{"stream":{},"values":[["1","ERROR db timeout"],["2","panic: `+"```"+` nil"]]}]}}`)
		}
	}))
	defer srv.Close()
	c := config.Config{Logs: config.Backend{URL: srv.URL}}
	c.Defaults()
	q, err := NewLogs(c.Logs, fake.NewClientset())
	if err != nil {
		t.Fatal(err)
	}
	problems, err := q.Poll(context.Background())
	if err != nil || len(problems) != 1 {
		t.Fatalf("%v %+v", err, problems)
	}
	p := problems[0]
	if p.Title != "api in voters logged 42 errors in 5 minutes" || !strings.Contains(p.Details, "ERROR db timeout") ||
		strings.Count(p.Details, "```") != 2 {
		t.Errorf("unexpected problem %+v", p)
	}
}

func svc(ns, name string, ports ...int32) *corev1.Service {
	s := &corev1.Service{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name}}
	for _, p := range ports {
		s.Spec.Ports = append(s.Spec.Ports, corev1.ServicePort{Port: p})
	}
	return s
}

func otelPod() *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Namespace: "otel", Name: "otel-gateway-0"},
		Spec:       corev1.PodSpec{Containers: []corev1.Container{{Image: "otel/opentelemetry-collector-contrib:0.140.0"}}},
		Status:     corev1.PodStatus{Phase: corev1.PodRunning},
	}
}

func TestDiscovery(t *testing.T) {
	cfg := backend(nil, "")
	// No collectors: inactive, and not looked for again for a while
	client := fake.NewClientset(svc("victoria-metrics", "vmsingle-vm", 8428))
	q, _ := NewMetrics(cfg, client)
	q.now = func() time.Time { return now }
	if _, err := q.Poll(context.Background()); !errors.Is(err, ErrInactive) {
		t.Fatalf("expected inactive without collectors, got %v", err)
	}
	if st := q.Status(); !strings.Contains(fmt.Sprint(st["inactive"]), "collectors") {
		t.Errorf("unexpected status %v", st)
	}

	client = fake.NewClientset(otelPod(), svc("grafana", "grafana", 80), svc("monitoring", "prometheus-server", 80),
		svc("victoria-metrics", "vmsingle-vm", 8429, 8428), svc("loki", "loki", 3100, 9095))
	q, _ = NewMetrics(cfg, client)
	if u, err := q.resolve(context.Background()); err != nil || u != "http://vmsingle-vm.victoria-metrics.svc:8428" {
		t.Errorf("VictoriaMetrics should be preferred: %s %v", u, err)
	}
	l, _ := NewLogs(cfg, client)
	if u, err := l.resolve(context.Background()); err != nil || u != "http://loki.loki.svc:3100" {
		t.Errorf("unexpected Loki URL %s %v", u, err)
	}
	client = fake.NewClientset(otelPod(), svc("mimir", "mimir-query-frontend", 8080))
	q, _ = NewMetrics(cfg, client)
	if u, _ := q.resolve(context.Background()); u != "http://mimir-query-frontend.mimir.svc:8080/prometheus" {
		t.Errorf("unexpected Mimir URL %s", u)
	}
	// Collectors but no backend
	cfg.IgnoreCollectors = true
	l, _ = NewLogs(cfg, fake.NewClientset())
	if _, err := l.resolve(context.Background()); !errors.Is(err, ErrInactive) {
		t.Errorf("expected inactive without a backend, got %v", err)
	}
}
