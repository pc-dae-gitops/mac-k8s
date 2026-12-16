// Package sources has the monitor's sources: the alert webhook (alerts), which the alerting stack sends its
// notifications to, and the Kubernetes API checks (k8s), the fallback for a cluster without an alerting stack.
package sources

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}
