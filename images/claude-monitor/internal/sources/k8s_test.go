package sources

import (
	"context"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynamicfake "k8s.io/client-go/dynamic/fake"
	"k8s.io/client-go/kubernetes/fake"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

var now = time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)

func ptr[T any](v T) *T { return &v }

func k8sConfig() config.K8s {
	c := config.Config{}
	c.Defaults()
	c.K8s.ExcludeNamespaces = []string{"ignored"}
	return c.K8s
}

func pod(ns, name, rs, hash string, status corev1.PodStatus, created time.Time) *corev1.Pod {
	p := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name, CreationTimestamp: metav1.NewTime(created), Labels: map[string]string{}},
		Status:     status,
	}
	if rs != "" {
		p.Labels["pod-template-hash"] = hash
		p.OwnerReferences = []metav1.OwnerReference{{Kind: "ReplicaSet", Name: rs, Controller: ptr(true)}}
	}
	return p
}

func waiting(reason, msg string) corev1.PodStatus {
	return corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: []corev1.ContainerStatus{{
		Name: "app", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: reason, Message: msg}},
		LastTerminationState: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{Reason: "Error", ExitCode: 1}},
	}}}
}

func flux(kind, apiVersion, ns, name, status string, suspended bool) *unstructured.Unstructured {
	return &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": apiVersion, "kind": kind,
		"metadata": map[string]any{"namespace": ns, "name": name},
		"spec":     map[string]any{"suspend": suspended},
		"status": map[string]any{"conditions": []any{
			map[string]any{"type": "Ready", "status": status, "reason": "ReconciliationFailed", "message": "kustomize build failed"},
		}},
	}}
}

func keys(problems []problem.Problem) map[string]problem.Problem {
	m := map[string]problem.Problem{}
	for _, p := range problems {
		m[p.Key] = p
	}
	return m
}

func TestK8s(t *testing.T) {
	restarted := corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: []corev1.ContainerStatus{{
		Name: "app", RestartCount: 5, State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{}},
		LastTerminationState: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{
			Reason: "OOMKilled", ExitCode: 137, FinishedAt: metav1.NewTime(now.Add(-5 * time.Minute))}},
	}}}
	oldRestart := restarted.DeepCopy()
	oldRestart.ContainerStatuses[0].LastTerminationState.Terminated.FinishedAt = metav1.NewTime(now.Add(-2 * time.Hour))
	pending := corev1.PodStatus{Phase: corev1.PodPending, Conditions: []corev1.PodCondition{{
		Type: corev1.PodScheduled, Status: corev1.ConditionFalse, Reason: "Unschedulable", Message: "0/1 nodes are available"}}}
	client := fake.NewClientset(
		pod("voters", "api-abc-1", "api-abc", "abc", waiting("CrashLoopBackOff", "back-off"), now),
		pod("voters", "api-abc-2", "api-abc", "abc", waiting("CrashLoopBackOff", "back-off"), now),
		pod("voters", "web-1", "", "", waiting("ImagePullBackOff", "not found"), now),
		pod("voters", "db-0", "", "", restarted, now),
		pod("voters", "old-0", "", "", *oldRestart, now),
		pod("voters", "pending-new", "", "", pending, now.Add(-time.Minute)),
		pod("voters", "pending-old", "", "", pending, now.Add(-10*time.Minute)),
		pod("ignored", "crash", "", "", waiting("CrashLoopBackOff", ""), now),
		pod("voters", "fine", "", "", corev1.PodStatus{Phase: corev1.PodRunning}, now),
		&appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Namespace: "voters", Name: "api"}, Status: appsv1.DeploymentStatus{
			Conditions: []appsv1.DeploymentCondition{{Type: appsv1.DeploymentProgressing, Status: corev1.ConditionFalse, Reason: "ProgressDeadlineExceeded"}}}},
		&appsv1.StatefulSet{ObjectMeta: metav1.ObjectMeta{Namespace: "voters", Name: "db"}, Spec: appsv1.StatefulSetSpec{Replicas: ptr(int32(2))},
			Status: appsv1.StatefulSetStatus{ReadyReplicas: 1}},
		&appsv1.DaemonSet{ObjectMeta: metav1.ObjectMeta{Namespace: "otel", Name: "node"}, Status: appsv1.DaemonSetStatus{NumberUnavailable: 1, DesiredNumberScheduled: 3}},
		&batchv1.Job{ObjectMeta: metav1.ObjectMeta{Namespace: "voters", Name: "loader-123",
			OwnerReferences: []metav1.OwnerReference{{Kind: "CronJob", Name: "loader"}}},
			Status: batchv1.JobStatus{Conditions: []batchv1.JobCondition{{Type: batchv1.JobFailed, Status: corev1.ConditionTrue,
				LastTransitionTime: metav1.NewTime(now.Add(-time.Hour)), Reason: "BackoffLimitExceeded"}}}},
		&batchv1.Job{ObjectMeta: metav1.ObjectMeta{Namespace: "voters", Name: "ancient"},
			Status: batchv1.JobStatus{Conditions: []batchv1.JobCondition{{Type: batchv1.JobFailed, Status: corev1.ConditionTrue,
				LastTransitionTime: metav1.NewTime(now.Add(-48 * time.Hour))}}}},
		&corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "n1"}, Status: corev1.NodeStatus{Conditions: []corev1.NodeCondition{
			{Type: corev1.NodeReady, Status: corev1.ConditionFalse, Reason: "KubeletNotReady"},
			{Type: corev1.NodeDiskPressure, Status: corev1.ConditionTrue}}}},
		&corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "n2"}, Status: corev1.NodeStatus{Conditions: []corev1.NodeCondition{
			{Type: corev1.NodeReady, Status: corev1.ConditionTrue}, {Type: corev1.NodeMemoryPressure, Status: corev1.ConditionFalse}}}},
		&corev1.PersistentVolumeClaim{ObjectMeta: metav1.ObjectMeta{Namespace: "voters", Name: "data", CreationTimestamp: metav1.NewTime(now.Add(-time.Hour))},
			Status: corev1.PersistentVolumeClaimStatus{Phase: corev1.ClaimPending}},
	)
	scheme := runtime.NewScheme()
	dyn := dynamicfake.NewSimpleDynamicClientWithCustomListKinds(scheme, fluxListKinds(),
		flux("Kustomization", "kustomize.toolkit.fluxcd.io/v1", "flux-system", "apps", "False", false),
		flux("Kustomization", "kustomize.toolkit.fluxcd.io/v1", "flux-system", "paused", "False", true),
		flux("HelmRelease", "helm.toolkit.fluxcd.io/v2", "grafana", "grafana", "Unknown", false),
		flux("GitRepository", "source.toolkit.fluxcd.io/v1", "flux-system", "flux-system", "True", false),
	)
	k := NewK8s(k8sConfig(), client, dyn)
	k.now = func() time.Time { return now }
	problems, err := k.Poll(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	got := keys(problems)
	want := []string{
		"k8s/CrashLoopBackOff/voters/Deployment/api",
		"k8s/ImagePullBackOff/voters/Pod/web-1",
		"k8s/OOMKilled/voters/Pod/db-0",
		"k8s/Pending/voters/Pod/pending-old",
		"k8s/ProgressDeadlineExceeded/voters/Deployment/api",
		"k8s/NotReady/voters/StatefulSet/db",
		"k8s/Unavailable/otel/DaemonSet/node",
		"k8s/JobFailed/voters/CronJob/loader",
		"k8s/NodeNotReady/n1",
		"k8s/DiskPressure/n1",
		"k8s/ClaimPending/voters/PersistentVolumeClaim/data",
		"k8s/FluxNotReady/flux-system/Kustomization/apps",
	}
	for _, w := range want {
		if _, ok := got[w]; !ok {
			t.Errorf("missing %s", w)
		}
	}
	if len(got) != len(want) {
		for k := range got {
			t.Logf("got %s", k)
		}
		t.Errorf("got %d problems, want %d", len(got), len(want))
	}
	crash := got["k8s/CrashLoopBackOff/voters/Deployment/api"]
	if crash.Severity != "critical" || strings.Count(crash.Details, "pod api-abc-") != 2 || crash.Labels["kind"] != "Deployment" {
		t.Errorf("the Deployment's pods should be one critical problem: %+v", crash)
	}
	if got["k8s/NodeNotReady/n1"].Severity != "critical" {
		t.Error("a node that isn't ready is critical")
	}
}

func fluxListKinds() map[schema.GroupVersionResource]string {
	m := map[schema.GroupVersionResource]string{}
	for _, fr := range fluxResources {
		m[fr.gvr] = fr.kind + "List"
	}
	return m
}

func TestK8sNamespacesAndNoFlux(t *testing.T) {
	cfg := k8sConfig()
	cfg.Namespaces = []string{"voters"}
	client := fake.NewClientset(
		pod("voters", "web-1", "", "", waiting("ErrImagePull", ""), now),
		pod("other", "web-1", "", "", waiting("ErrImagePull", ""), now),
	)
	k := NewK8s(cfg, client, nil)
	problems, err := k.Poll(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(problems) != 1 || problems[0].Labels["namespace"] != "voters" {
		t.Errorf("only the voters namespace should be checked: %+v", problems)
	}
}
