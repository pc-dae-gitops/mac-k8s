package sources

import (
	"context"
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

// The container waiting reasons that are problems
var badWaiting = []string{
	"CrashLoopBackOff", "ImagePullBackOff", "ErrImagePull", "CreateContainerConfigError", "CreateContainerError",
	"InvalidImageName", "RunContainerError",
}

// The Flux objects whose Ready condition is checked
var fluxResources = []struct {
	gvr  schema.GroupVersionResource
	kind string
}{
	{schema.GroupVersionResource{Group: "kustomize.toolkit.fluxcd.io", Version: "v1", Resource: "kustomizations"}, "Kustomization"},
	{schema.GroupVersionResource{Group: "helm.toolkit.fluxcd.io", Version: "v2", Resource: "helmreleases"}, "HelmRelease"},
	{schema.GroupVersionResource{Group: "source.toolkit.fluxcd.io", Version: "v1", Resource: "gitrepositories"}, "GitRepository"},
	{schema.GroupVersionResource{Group: "source.toolkit.fluxcd.io", Version: "v1", Resource: "helmrepositories"}, "HelmRepository"},
	{schema.GroupVersionResource{Group: "source.toolkit.fluxcd.io", Version: "v1", Resource: "ocirepositories"}, "OCIRepository"},
}

// K8s checks the cluster through the Kubernetes API: pods that crash, can't pull their image or stay pending, workloads
// that aren't available, failed Jobs, nodes that aren't ready or are under pressure, pending volume claims, and Flux
// objects that aren't ready
type K8s struct {
	cfg     config.K8s
	client  kubernetes.Interface
	dynamic dynamic.Interface
	now     func() time.Time
	// The window in which a container's last restart counts
	restartWindow time.Duration
}

// NewK8s makes the k8s source, dynamicClient may be nil, Flux isn't checked then
func NewK8s(cfg config.K8s, client kubernetes.Interface, dynamicClient dynamic.Interface) *K8s {
	return &K8s{cfg: cfg, client: client, dynamic: dynamicClient, now: time.Now, restartWindow: 15 * time.Minute}
}

func (k *K8s) Mode() string { return config.ModeK8s }

func (k *K8s) Status() map[string]any {
	return map[string]any{"namespaces": k.cfg.Namespaces, "excludeNamespaces": k.cfg.ExcludeNamespaces, "flux": *k.cfg.Flux}
}

func (k *K8s) wanted(ns string) bool {
	if slices.Contains(k.cfg.ExcludeNamespaces, ns) {
		return false
	}
	return len(k.cfg.Namespaces) == 0 || ns == "" || slices.Contains(k.cfg.Namespaces, ns)
}

// collector groups the problems by key, e.g. the pods of one Deployment with the same reason are one problem
type collector struct {
	problems map[string]*problem.Problem
	items    map[string][]string
}

func (c *collector) add(key, severity, title, item string, labels map[string]string) {
	if c.problems == nil {
		c.problems = map[string]*problem.Problem{}
		c.items = map[string][]string{}
	}
	if _, ok := c.problems[key]; !ok {
		c.problems[key] = &problem.Problem{Key: key, Mode: config.ModeK8s, Severity: severity, Title: title, Labels: labels}
	}
	c.items[key] = append(c.items[key], item)
}

func (c *collector) list() []problem.Problem {
	out := make([]problem.Problem, 0, len(c.problems))
	for key, p := range c.problems {
		items := c.items[key]
		sort.Strings(items)
		more := ""
		if len(items) > 10 {
			more = fmt.Sprintf("\n- and %d more", len(items)-10)
			items = items[:10]
		}
		p.Details = "- " + strings.Join(items, "\n- ") + more
		out = append(out, *p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out
}

// Poll lists the cluster's objects and returns their problems
func (k *K8s) Poll(ctx context.Context) ([]problem.Problem, error) {
	c := &collector{}
	checks := []func(context.Context, *collector) error{k.pods, k.workloads, k.jobs, k.nodes, k.claims}
	if *k.cfg.Flux && k.dynamic != nil {
		checks = append(checks, k.flux)
	}
	for _, check := range checks {
		if err := check(ctx, c); err != nil {
			return nil, err
		}
	}
	return c.list(), nil
}

// owner is the workload that owns a pod, the Deployment for a ReplicaSet's pod
func owner(pod *corev1.Pod) (kind, name string) {
	for _, ref := range pod.OwnerReferences {
		if ref.Controller == nil || !*ref.Controller {
			continue
		}
		if ref.Kind == "ReplicaSet" {
			if hash := pod.Labels["pod-template-hash"]; hash != "" && strings.HasSuffix(ref.Name, "-"+hash) {
				return "Deployment", strings.TrimSuffix(ref.Name, "-"+hash)
			}
		}
		return ref.Kind, ref.Name
	}
	return "Pod", pod.Name
}

func (k *K8s) pods(ctx context.Context, c *collector) error {
	pods, err := k.client.CoreV1().Pods("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return fmt.Errorf("listing pods: %w", err)
	}
	now := k.now()
	for i := range pods.Items {
		pod := &pods.Items[i]
		if !k.wanted(pod.Namespace) || pod.DeletionTimestamp != nil {
			continue
		}
		kind, name := owner(pod)
		labels := map[string]string{"namespace": pod.Namespace, "kind": kind, "name": name}
		where := fmt.Sprintf("%s %s/%s", kind, pod.Namespace, name)
		statuses := append(append([]corev1.ContainerStatus{}, pod.Status.InitContainerStatuses...), pod.Status.ContainerStatuses...)
		found := false
		for _, cs := range statuses {
			if w := cs.State.Waiting; w != nil && slices.Contains(badWaiting, w.Reason) {
				item := fmt.Sprintf("pod %s container %s: %s, %s", pod.Name, cs.Name, w.Reason, truncate(w.Message, 300))
				if t := cs.LastTerminationState.Terminated; t != nil {
					item += fmt.Sprintf(" (last exit: %s, code %d)", t.Reason, t.ExitCode)
				}
				severity := "warning"
				if w.Reason == "CrashLoopBackOff" {
					severity = "critical"
				}
				c.add(problem.Key("k8s", w.Reason, pod.Namespace, kind, name), severity, fmt.Sprintf("%s: %s", where, w.Reason), item, labels)
				found = true
				break
			}
		}
		if found {
			continue
		}
		for _, cs := range statuses {
			t := cs.LastTerminationState.Terminated
			if cs.RestartCount >= k.cfg.RestartThreshold && t != nil && now.Sub(t.FinishedAt.Time) <= k.restartWindow {
				item := fmt.Sprintf("pod %s container %s: %d restarts, last exit %s, code %d, at %s", pod.Name, cs.Name,
					cs.RestartCount, t.Reason, t.ExitCode, t.FinishedAt.UTC().Format(time.RFC3339))
				reason := "Restarting"
				if t.Reason == "OOMKilled" {
					reason = "OOMKilled"
				}
				c.add(problem.Key("k8s", reason, pod.Namespace, kind, name), "warning", fmt.Sprintf("%s: containers %s", where, strings.ToLower(reason)), item, labels)
				found = true
				break
			}
		}
		if found {
			continue
		}
		if pod.Status.Phase == corev1.PodPending && now.Sub(pod.CreationTimestamp.Time) >= k.cfg.PendingAfter.Duration {
			msg := "pending"
			for _, cond := range pod.Status.Conditions {
				if cond.Type == corev1.PodScheduled && cond.Status == corev1.ConditionFalse {
					msg = fmt.Sprintf("not scheduled, %s: %s", cond.Reason, truncate(cond.Message, 300))
				}
			}
			c.add(problem.Key("k8s", "Pending", pod.Namespace, kind, name), "warning", fmt.Sprintf("%s: pods pending", where),
				fmt.Sprintf("pod %s %s, since %s", pod.Name, msg, pod.CreationTimestamp.UTC().Format(time.RFC3339)), labels)
		}
	}
	return nil
}

func (k *K8s) workloads(ctx context.Context, c *collector) error {
	deployments, err := k.client.AppsV1().Deployments("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return fmt.Errorf("listing deployments: %w", err)
	}
	for _, d := range deployments.Items {
		if !k.wanted(d.Namespace) {
			continue
		}
		labels := map[string]string{"namespace": d.Namespace, "kind": "Deployment", "name": d.Name}
		for _, cond := range d.Status.Conditions {
			failed := (cond.Type == appsv1.DeploymentProgressing && cond.Status == corev1.ConditionFalse && cond.Reason == "ProgressDeadlineExceeded") ||
				(cond.Type == appsv1.DeploymentReplicaFailure && cond.Status == corev1.ConditionTrue)
			if failed {
				c.add(problem.Key("k8s", cond.Reason, d.Namespace, "Deployment", d.Name), "warning",
					fmt.Sprintf("Deployment %s/%s: %s", d.Namespace, d.Name, cond.Reason),
					fmt.Sprintf("%s: %s (%d of %d replicas available)", cond.Type, truncate(cond.Message, 300), d.Status.AvailableReplicas, d.Status.Replicas), labels)
			}
		}
	}
	statefulSets, err := k.client.AppsV1().StatefulSets("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return fmt.Errorf("listing statefulsets: %w", err)
	}
	for _, s := range statefulSets.Items {
		want := int32(1)
		if s.Spec.Replicas != nil {
			want = *s.Spec.Replicas
		}
		if !k.wanted(s.Namespace) || s.Status.ReadyReplicas >= want {
			continue
		}
		c.add(problem.Key("k8s", "NotReady", s.Namespace, "StatefulSet", s.Name), "warning",
			fmt.Sprintf("StatefulSet %s/%s: not ready", s.Namespace, s.Name),
			fmt.Sprintf("%d of %d replicas ready", s.Status.ReadyReplicas, want),
			map[string]string{"namespace": s.Namespace, "kind": "StatefulSet", "name": s.Name})
	}
	daemonSets, err := k.client.AppsV1().DaemonSets("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return fmt.Errorf("listing daemonsets: %w", err)
	}
	for _, d := range daemonSets.Items {
		if !k.wanted(d.Namespace) || d.Status.NumberUnavailable == 0 {
			continue
		}
		c.add(problem.Key("k8s", "Unavailable", d.Namespace, "DaemonSet", d.Name), "warning",
			fmt.Sprintf("DaemonSet %s/%s: pods unavailable", d.Namespace, d.Name),
			fmt.Sprintf("%d of %d pods unavailable", d.Status.NumberUnavailable, d.Status.DesiredNumberScheduled),
			map[string]string{"namespace": d.Namespace, "kind": "DaemonSet", "name": d.Name})
	}
	return nil
}

func (k *K8s) jobs(ctx context.Context, c *collector) error {
	jobs, err := k.client.BatchV1().Jobs("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return fmt.Errorf("listing jobs: %w", err)
	}
	now := k.now()
	for _, j := range jobs.Items {
		if !k.wanted(j.Namespace) {
			continue
		}
		for _, cond := range j.Status.Conditions {
			// A failure in the last day, a CronJob's failures are one problem
			if cond.Type != batchv1.JobFailed || cond.Status != corev1.ConditionTrue || now.Sub(cond.LastTransitionTime.Time) > 24*time.Hour {
				continue
			}
			kind, name := "Job", j.Name
			for _, ref := range j.OwnerReferences {
				if ref.Kind == "CronJob" {
					kind, name = "CronJob", ref.Name
				}
			}
			c.add(problem.Key("k8s", "JobFailed", j.Namespace, kind, name), "warning",
				fmt.Sprintf("%s %s/%s: job failed", kind, j.Namespace, name),
				fmt.Sprintf("job %s failed at %s, %s: %s", j.Name, cond.LastTransitionTime.UTC().Format(time.RFC3339), cond.Reason, truncate(cond.Message, 300)),
				map[string]string{"namespace": j.Namespace, "kind": kind, "name": name})
		}
	}
	return nil
}

func (k *K8s) nodes(ctx context.Context, c *collector) error {
	nodes, err := k.client.CoreV1().Nodes().List(ctx, metav1.ListOptions{})
	if err != nil {
		return fmt.Errorf("listing nodes: %w", err)
	}
	for _, n := range nodes.Items {
		labels := map[string]string{"kind": "Node", "name": n.Name}
		for _, cond := range n.Status.Conditions {
			switch {
			case cond.Type == corev1.NodeReady && cond.Status != corev1.ConditionTrue:
				c.add(problem.Key("k8s", "NodeNotReady", n.Name), "critical", fmt.Sprintf("Node %s is not ready", n.Name),
					fmt.Sprintf("Ready is %s since %s, %s: %s", cond.Status, cond.LastTransitionTime.UTC().Format(time.RFC3339), cond.Reason, truncate(cond.Message, 300)), labels)
			case cond.Type != corev1.NodeReady && cond.Status == corev1.ConditionTrue &&
				slices.Contains([]corev1.NodeConditionType{corev1.NodeMemoryPressure, corev1.NodeDiskPressure, corev1.NodePIDPressure, corev1.NodeNetworkUnavailable}, cond.Type):
				c.add(problem.Key("k8s", string(cond.Type), n.Name), "warning", fmt.Sprintf("Node %s: %s", n.Name, cond.Type),
					fmt.Sprintf("%s since %s: %s", cond.Type, cond.LastTransitionTime.UTC().Format(time.RFC3339), truncate(cond.Message, 300)), labels)
			}
		}
	}
	return nil
}

func (k *K8s) claims(ctx context.Context, c *collector) error {
	claims, err := k.client.CoreV1().PersistentVolumeClaims("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return fmt.Errorf("listing persistentvolumeclaims: %w", err)
	}
	now := k.now()
	for _, pvc := range claims.Items {
		if !k.wanted(pvc.Namespace) || pvc.Status.Phase != corev1.ClaimPending || now.Sub(pvc.CreationTimestamp.Time) < k.cfg.PendingAfter.Duration {
			continue
		}
		c.add(problem.Key("k8s", "ClaimPending", pvc.Namespace, "PersistentVolumeClaim", pvc.Name), "warning",
			fmt.Sprintf("PersistentVolumeClaim %s/%s is pending", pvc.Namespace, pvc.Name),
			fmt.Sprintf("pending since %s", pvc.CreationTimestamp.UTC().Format(time.RFC3339)),
			map[string]string{"namespace": pvc.Namespace, "kind": "PersistentVolumeClaim", "name": pvc.Name})
	}
	return nil
}

func (k *K8s) flux(ctx context.Context, c *collector) error {
	for _, fr := range fluxResources {
		list, err := k.dynamic.Resource(fr.gvr).Namespace("").List(ctx, metav1.ListOptions{})
		if apierrors.IsNotFound(err) {
			continue // Flux, or this kind, isn't installed
		}
		if err != nil {
			return fmt.Errorf("listing %s: %w", fr.gvr.Resource, err)
		}
		for _, obj := range list.Items {
			if !k.wanted(obj.GetNamespace()) {
				continue
			}
			if suspended, _, _ := unstructured.NestedBool(obj.Object, "spec", "suspend"); suspended {
				continue
			}
			conditions, _, _ := unstructured.NestedSlice(obj.Object, "status", "conditions")
			for _, ci := range conditions {
				cond, ok := ci.(map[string]any)
				// False, not Unknown, which is a reconciliation in progress
				if !ok || cond["type"] != "Ready" || cond["status"] != "False" {
					continue
				}
				reason, _ := cond["reason"].(string)
				message, _ := cond["message"].(string)
				c.add(problem.Key("k8s", "FluxNotReady", obj.GetNamespace(), fr.kind, obj.GetName()), "warning",
					fmt.Sprintf("%s %s/%s is not ready", fr.kind, obj.GetNamespace(), obj.GetName()),
					fmt.Sprintf("Ready is False, %s: %s", reason, truncate(message, 500)),
					map[string]string{"namespace": obj.GetNamespace(), "kind": fr.kind, "name": obj.GetName()})
			}
		}
	}
	return nil
}
