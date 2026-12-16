package sources

import (
	"context"
	"fmt"
	"slices"
	"strings"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

// CollectorsRunning is whether OpenTelemetry collectors run in the cluster, a running pod with an
// opentelemetry-collector image, and where
func CollectorsRunning(ctx context.Context, client kubernetes.Interface) (bool, string, error) {
	pods, err := client.CoreV1().Pods("").List(ctx, metav1.ListOptions{FieldSelector: "status.phase=Running"})
	if err != nil {
		return false, "", fmt.Errorf("listing pods: %w", err)
	}
	for _, pod := range pods.Items {
		for _, c := range pod.Spec.Containers {
			if strings.Contains(c.Image, "opentelemetry-collector") {
				return true, pod.Namespace + "/" + pod.Name, nil
			}
		}
	}
	return false, "", nil
}

// candidate is a kind of Service that is a backend, and its query API's path
type candidate struct {
	name  string
	match func(svc *corev1.Service) bool
	ports []int32
	path  string
}

func hasPrefix(prefix string) func(*corev1.Service) bool {
	return func(svc *corev1.Service) bool { return strings.HasPrefix(svc.Name, prefix) }
}

// The metrics backends, in order of preference: VictoriaMetrics single node or cluster, Mimir, Prometheus
var metricsCandidates = []candidate{
	{name: "VictoriaMetrics", match: hasPrefix("vmsingle-"), ports: []int32{8428}},
	{name: "VictoriaMetrics cluster", match: hasPrefix("vmselect-"), ports: []int32{8481}, path: "/select/0/prometheus"},
	{name: "Mimir", match: func(svc *corev1.Service) bool {
		return strings.Contains(svc.Namespace, "mimir") && strings.HasSuffix(svc.Name, "query-frontend")
	}, ports: []int32{8080}, path: "/prometheus"},
	{name: "Prometheus", match: func(svc *corev1.Service) bool {
		return slices.Contains([]string{"prometheus-operated", "prometheus", "prometheus-server"}, svc.Name) ||
			strings.HasSuffix(svc.Name, "-prometheus")
	}, ports: []int32{9090, 80}},
}

// The logs backends: Loki, single binary, or the gateway, read path or query frontend of a distributed one
var logsCandidates = []candidate{
	{name: "Loki", match: func(svc *corev1.Service) bool {
		return slices.Contains([]string{"loki", "loki-gateway", "loki-read", "loki-query-frontend"}, svc.Name)
	}, ports: []int32{3100, 80}},
}

// findBackend is the URL of the first Service that is one of the candidates, and the candidate's name
func findBackend(ctx context.Context, client kubernetes.Interface, candidates []candidate) (string, string, error) {
	services, err := client.CoreV1().Services("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return "", "", fmt.Errorf("listing services: %w", err)
	}
	for _, cand := range candidates {
		for i := range services.Items {
			svc := &services.Items[i]
			if !cand.match(svc) || len(svc.Spec.Ports) == 0 {
				continue
			}
			port := svc.Spec.Ports[0].Port
			for _, want := range cand.ports {
				if slices.ContainsFunc(svc.Spec.Ports, func(p corev1.ServicePort) bool { return p.Port == want }) {
					port = want
					break
				}
			}
			return fmt.Sprintf("http://%s.%s.svc:%d%s", svc.Name, svc.Namespace, port, cand.path), cand.name, nil
		}
	}
	return "", "", nil
}
