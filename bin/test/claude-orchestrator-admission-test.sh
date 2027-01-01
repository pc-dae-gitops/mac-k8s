#!/usr/bin/env bash

# Checks the Claude orchestrator's recovery actions, issue #136, against a real Kubernetes API server: envtest's
# kube-apiserver and etcd, at the kind cluster's version, with the chart's actions RBAC and ValidatingAdmissionPolicy
# applied, local-cluster/apps/claude-orchestrator/chart with config.actions.enabled.
# - the server's own code, claude_orchestrator.actions, makes each action as the orchestrator's ServiceAccount, and the
#   API server lets each through: restart, delete, reconcile, force, suspend, resume and uninstall-without-hooks, on a
#   HelmRelease being deleted whose uninstall failed, issue #161, also one without spec.uninstall, to which the API
#   server adds the HelmRelease CRD's deletionPropagation default, issue #198, refused while dry runs of deletes show
#   its custom resources are still there, issue #164, and delete-custom-resources, its own custom resources, issue #163,
#   and delete-orphaned, a PushSecret and a Job a removed HelmRelease left behind, issue #242, refused for one whose
#   HelmRelease still exists or whose deletionPolicy would delete the value it pushed
# - the same ServiceAccount, with kubectl, is refused everything else: a patch of a setting, a label or another
#   annotation, a scale, a create, a delete of something nothing recreates, of a Secret, a PVC, a Kustomization or a
#   Namespace, of a custom resource that isn't a Helm release's, of a PushSecret without Flux's labels or whose
#   deletionPolicy is Delete, and anything in a denied namespace, so the policy holds
#   even if the server's code gets it wrong
# - the alert context bundle's read-only RBAC, issue #251, lets it list pods, events, HelmReleases and Kustomizations
#   and read pods' logs only in its logNamespaces, voters here, and nothing more: no logs elsewhere, no Secrets,
#   ConfigMaps, watches, event creates, exec or node proxy
# - with a config.actions.allowed of its own, issue #166, that adds a kind, a cert-manager Certificate, to delete, and
#   turns suspend, resume and uninstall-without-hooks off, the RBAC and policy the chart renders from it let the new
#   kind's delete through, and refuse what it turned off, delete-custom-resources' and delete-orphaned's deletes too
# Installs envtest with bin/ci-tools.sh. Needs helm, yq, openssl and python3 with the server's code.
# Usage: bin/test/claude-orchestrator-admission-test.sh
# Version: 1.8

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." &>/dev/null && pwd)"
CHART="${ROOT_DIR}/local-cluster/apps/claude-orchestrator/chart"
IMAGE_DIR="${ROOT_DIR}/images/claude-orchestrator"
ENVTEST_VERSION="${ENVTEST_VERSION:-1.37.0}"
PYTHON="${PYTHON:-python3}"

"${ROOT_DIR}/bin/ci-tools.sh" envtest
ENVTEST="${HOME}/.local/envtest/${ENVTEST_VERSION}"

work="$(mktemp -d)"
pids=()
# Stops the API server before etcd, the reverse of starting them, as the API server can hang shutting down without
# etcd, and kills whatever hasn't stopped after 10 seconds
function cleanup() {
    local i pid
    for ((i = ${#pids[@]} - 1; i >= 0; i--)); do
        pid="${pids[i]}"
        kill "${pid}" 2> /dev/null || continue
        for _ in $(seq 20); do kill -0 "${pid}" 2> /dev/null || break; sleep 0.5; done
        kill -9 "${pid}" 2> /dev/null || true
    done
    rm -rf "${work}"
}
trap cleanup EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

function free_port() {
    "${PYTHON}" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

echo "--- starting etcd and kube-apiserver ${ENVTEST_VERSION}"
etcd_port="$(free_port)"
peer_port="$(free_port)"
api_port="$(free_port)"
"${ENVTEST}/etcd" --data-dir "${work}/etcd" --listen-client-urls "http://127.0.0.1:${etcd_port}" \
    --advertise-client-urls "http://127.0.0.1:${etcd_port}" --listen-peer-urls "http://127.0.0.1:${peer_port}" \
    --initial-advertise-peer-urls "http://127.0.0.1:${peer_port}" \
    --initial-cluster "default=http://127.0.0.1:${peer_port}" > "${work}/etcd.log" 2>&1 &
pids+=($!)
openssl genrsa -out "${work}/sa.key" 2048 2> /dev/null
openssl rsa -in "${work}/sa.key" -pubout -out "${work}/sa.pub" 2> /dev/null
admin_token="$(openssl rand -hex 16)"
sa_token="$(openssl rand -hex 16)"
sa_user="system:serviceaccount:claude-orchestrator:claude-orchestrator"
# The admin, and the orchestrator's ServiceAccount as the API server sees it, by a static token
cat > "${work}/tokens.csv" <<TOKENS
${admin_token},admin,admin,"system:masters"
${sa_token},${sa_user},orchestrator-uid,"system:serviceaccounts,system:serviceaccounts:claude-orchestrator,system:authenticated"
TOKENS
"${ENVTEST}/kube-apiserver" --etcd-servers "http://127.0.0.1:${etcd_port}" --cert-dir "${work}/certs" \
    --bind-address 127.0.0.1 --secure-port "${api_port}" --token-auth-file "${work}/tokens.csv" \
    --authorization-mode RBAC --service-account-issuer https://kubernetes.default.svc \
    --service-account-key-file "${work}/sa.pub" --service-account-signing-key-file "${work}/sa.key" \
    --service-cluster-ip-range 10.0.0.0/24 --disable-admission-plugins ServiceAccount > "${work}/apiserver.log" 2>&1 &
pids+=($!)

function k() {
    "${ENVTEST}/kubectl" --server "https://127.0.0.1:${api_port}" --insecure-skip-tls-verify --token "${admin_token}" "$@"
}
function as_sa() {
    "${ENVTEST}/kubectl" --server "https://127.0.0.1:${api_port}" --insecure-skip-tls-verify --token "${sa_token}" "$@"
}
ready=false
for _ in $(seq 120); do
    if k get --raw /readyz > /dev/null 2>&1; then ready=true; break; fi
    sleep 0.5
done
if [[ "${ready}" != true ]]; then
    tail -20 "${work}/apiserver.log" >&2
    echo "FAIL: the API server didn't start" >&2
    exit 1
fi

echo "--- the Flux CRDs, the chart's RBAC and admission policy"
# A kind's schema, by default any object. The HelmRelease's has Flux's default for spec.uninstall.deletionPropagation,
# which the API server adds when an update creates spec.uninstall, before admission, issue #198
function crd() {
    local group="$1" version="$2" kind="$3" plural="$4"
    local schema="{type: object, x-kubernetes-preserve-unknown-fields: true}"
    [[ $# -lt 5 ]] || schema="$5"
    cat <<CRD
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: ${plural}.${group}
spec:
  group: ${group}
  scope: Namespaced
  names: {kind: ${kind}, plural: ${plural}, singular: ${kind,,}, listKind: ${kind}List}
  versions:
    - name: ${version}
      served: true
      storage: true
      schema:
        openAPIV3Schema: ${schema}
CRD
}
{
    crd kustomize.toolkit.fluxcd.io v1 Kustomization kustomizations
    open="type: object, x-kubernetes-preserve-unknown-fields: true"
    uninstall="{${open}, properties: {deletionPropagation: {type: string, default: background}}}"
    crd helm.toolkit.fluxcd.io v2 HelmRelease helmreleases \
        "{${open}, properties: {spec: {${open}, properties: {uninstall: ${uninstall}}}}}"
    crd source.toolkit.fluxcd.io v1 GitRepository gitrepositories
    crd cert-manager.io v1 Certificate certificates
    crd operator.victoriametrics.com v1beta1 VMSingle vmsingles
    crd external-secrets.io v1alpha1 PushSecret pushsecrets
} > "${work}/crds.yaml"
k apply -f "${work}/crds.yaml" > /dev/null
k wait --for condition=Established crd --all --timeout 60s > /dev/null

cat > "${work}/values.yaml" <<'VALUES'
config:
  actions:
    enabled: true
  contextBundle:
    logNamespaces: [voters]
  repositories:
    - repo: example/repository
      namespace: claude-example-repository
VALUES
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/values.yaml" \
    > "${work}/chart.yaml"
yq 'select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding" or .kind == "ValidatingAdmissionPolicy" or
    .kind == "ValidatingAdmissionPolicyBinding" or .kind == "Role" or .kind == "RoleBinding")' "${work}/chart.yaml" \
    > "${work}/policy.yaml"
for ns in voters flux-system claude-orchestrator claude-example-repository; do k create namespace "${ns}" > /dev/null; done
if ! k apply -f "${work}/policy.yaml" > "${work}/apply.log" 2>&1; then
    cat "${work}/apply.log" >&2
    echo "FAIL: the chart's RBAC and admission policy don't apply" >&2
    exit 1
fi
# The policy's CEL is type checked when it is applied: a warning or a typeChecking status means an expression is wrong
vap="claude-orchestrator-claude-orchestrator-actions"
for _ in $(seq 20); do
    [[ "$(k get validatingadmissionpolicy "${vap}" -o jsonpath='{.status.observedGeneration}')" == 1 ]] && break
    sleep 0.5
done
type_errors="$(k get validatingadmissionpolicy "${vap}" -o jsonpath='{.status.typeChecking.expressionWarnings}')"
[[ -z "${type_errors}" ]] || fail "the admission policy's expressions don't type check: ${type_errors}"

echo "--- the objects to act on"
owner='[{"apiVersion": "apps/v1", "kind": "ReplicaSet", "name": "web-1", "uid": "8a1b2c3d-0000-4000-8000-000000000001", "controller": true}]'
k apply -f - > /dev/null <<OBJECTS
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: voters, labels: {app: web}, annotations: {team: voters}}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}, annotations: {prometheus.io/scrape: "true"}}
    spec: {containers: [{name: web, image: "nginx:1.29"}]}
---
apiVersion: v1
kind: Pod
metadata: {name: web-1-abc, namespace: voters, ownerReferences: ${owner}}
spec: {containers: [{name: web, image: "nginx:1.29"}]}
---
apiVersion: v1
kind: Pod
metadata: {name: lone, namespace: voters}
spec: {containers: [{name: web, image: "nginx:1.29"}]}
---
apiVersion: v1
kind: Pod
metadata: {name: controller-abc, namespace: flux-system, ownerReferences: ${owner}}
spec: {containers: [{name: c, image: "nginx:1.29"}]}
---
apiVersion: batch/v1
kind: Job
metadata: {name: migrate, namespace: voters, labels: {kustomize.toolkit.fluxcd.io/name: voters}}
spec:
  template:
    spec: {restartPolicy: Never, containers: [{name: m, image: "busybox:1.37"}]}
---
apiVersion: v1
kind: Secret
metadata: {name: creds, namespace: voters, labels: {kustomize.toolkit.fluxcd.io/name: voters, helm.toolkit.fluxcd.io/name: operator}}
stringData: {password: not-a-real-one}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data, namespace: voters, labels: {kustomize.toolkit.fluxcd.io/name: voters}}
spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: voters, namespace: voters, annotations: {owner: platform}}
spec: {interval: 10m, prune: true, path: ./voters}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: apps, namespace: flux-system}
spec: {interval: 10m, prune: true}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: otel, namespace: voters}
spec: {interval: 5m, values: {replicas: 1}}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: held, namespace: voters}
spec: {interval: 5m, suspend: true}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: stuck, namespace: voters, finalizers: [finalizers.fluxcd.io]}
spec: {interval: 5m, values: {replicas: 1}, uninstall: {timeout: 5m}}
status:
  conditions: [{type: Ready, status: "False", reason: UninstallFailed, message: "Hook pre-delete failed",
                lastTransitionTime: "2026-12-27T09:42:00Z"}]
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: bare, namespace: voters, finalizers: [finalizers.fluxcd.io]}
spec: {interval: 5m, values: {replicas: 1}}
status:
  conditions: [{type: Ready, status: "False", reason: UninstallFailed, message: "Hook pre-delete failed",
                lastTransitionTime: "2026-12-27T09:42:00Z"}]
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: leaving, namespace: voters, finalizers: [finalizers.fluxcd.io]}
spec: {interval: 5m}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: operator, namespace: voters, finalizers: [finalizers.fluxcd.io]}
spec: {interval: 5m}
status:
  conditions: [{type: Ready, status: "False", reason: UninstallFailed, message: "Hook pre-delete failed",
                lastTransitionTime: "2026-12-27T09:42:00Z"}]
  inventory:
    entries:
      - {id: voters_vm_operator.victoriametrics.com_VMSingle, v: v1beta1}
      - {id: voters_held_operator.victoriametrics.com_VMSingle, v: v1beta1}
      - {id: voters_web_apps_Deployment, v: v1}
      - {id: _vmsingles.operator.victoriametrics.com_apiextensions.k8s.io_CustomResourceDefinition, v: v1}
---
apiVersion: operator.victoriametrics.com/v1beta1
kind: VMSingle
metadata: {name: vm, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: operator}}
spec: {retentionPeriod: 14d}
---
apiVersion: operator.victoriametrics.com/v1beta1
kind: VMSingle
metadata: {name: held, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: operator},
           finalizers: [apps.victoriametrics.com/finalizer]}
spec: {retentionPeriod: 14d}
---
apiVersion: operator.victoriametrics.com/v1beta1
kind: VMSingle
metadata: {name: unlabelled, namespace: voters}
spec: {retentionPeriod: 14d}
---
apiVersion: operator.victoriametrics.com/v1beta1
kind: VMSingle
metadata: {name: system, namespace: flux-system, labels: {helm.toolkit.fluxcd.io/name: operator}}
spec: {retentionPeriod: 14d}
---
apiVersion: operator.victoriametrics.com/v1beta1
kind: VMSingle
metadata: {name: spare, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: operator}}
spec: {retentionPeriod: 14d}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: labelled, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: operator}}
spec: {interval: 5m}
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata: {name: voters, namespace: voters}
spec: {interval: 1m, url: "https://example.com/voters"}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: web, namespace: voters, labels: {kustomize.toolkit.fluxcd.io/name: voters}}
spec: {secretName: web-tls}
---
apiVersion: v1
kind: Pod
metadata: {name: web-2-abc, namespace: voters, ownerReferences: ${owner}}
spec: {containers: [{name: web, image: "nginx:1.29"}]}
---
apiVersion: batch/v1
kind: Job
metadata: {name: report, namespace: voters, labels: {kustomize.toolkit.fluxcd.io/name: voters}}
spec:
  template:
    spec: {restartPolicy: Never, containers: [{name: r, image: "busybox:1.37"}]}
---
# Issue #242: what the removed HelmRelease voters/grafana left behind, a hook PushSecret and Job
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata: {name: orphan, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: grafana, helm.toolkit.fluxcd.io/namespace: voters}}
spec: {deletionPolicy: None, secretStoreRefs: [{kind: SecretStore, name: vault}]}
---
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata: {name: spare-orphan, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: grafana}}
spec: {secretStoreRefs: [{kind: SecretStore, name: vault}]}
---
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata: {name: pushed, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: grafana}}
spec: {deletionPolicy: Delete, secretStoreRefs: [{kind: SecretStore, name: vault}]}
---
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata: {name: live, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: otel}}
spec: {deletionPolicy: None}
---
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata: {name: unlabelled, namespace: voters}
spec: {deletionPolicy: None}
---
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata: {name: owned, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: grafana}, ownerReferences: ${owner}}
spec: {deletionPolicy: None}
---
apiVersion: batch/v1
kind: Job
metadata: {name: hook, namespace: voters, labels: {helm.toolkit.fluxcd.io/name: grafana}}
spec:
  template:
    spec: {restartPolicy: Never, containers: [{name: h, image: "busybox:1.37"}]}
OBJECTS
# Being deleted, held by Flux's finalizer, as a HelmRelease whose uninstall fails is
k delete helmrelease stuck bare leaving operator -n voters --wait=false > /dev/null

# The policy takes a moment to take effect: wait until it refuses a change it must refuse
effective=false
for _ in $(seq 60); do
    as_sa patch deployment web -n voters --type merge -p '{"spec":{"replicas":3}}' > "${work}/probe" 2>&1 || true
    if grep -q "ValidatingAdmissionPolicy" "${work}/probe"; then
        effective=true
        break
    fi
    k patch deployment web -n voters --type merge -p '{"spec":{"replicas":2}}' > /dev/null
    sleep 0.5
done
[[ "${effective}" == true ]] || fail "the admission policy never took effect"

echo "--- the server's actions, as its ServiceAccount, are let through"
cat > "${work}/actions.py" <<'PY'
import json, ssl, sys, urllib.error, urllib.request
sys.path.insert(0, ".")
from claude_orchestrator.actions import Actions
from claude_orchestrator.config import parse
from claude_orchestrator.kube import Kube
from tests.fake import FakeGitHub

server, token = sys.argv[1], sys.argv[2]
context = ssl._create_unverified_context()

def transport(method, path, body, content_type):
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json"}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = content_type
    request = urllib.request.Request(server + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(request, context=context, timeout=30) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"null")

config = parse({"repositories": [{"repo": "example/repository", "namespace": "claude-example-repository"}],
                "dryRun": False, "actions": {"enabled": True, "dryRun": False, "maxPerHour": 100,
                                            "maxPerObjectPerHour": 100}})
github = FakeGitHub()
github.on("GET", "/repos/example/repository/actions/organization-variables", {"variables": []})
github.on("GET", "/repos/example/repository/issues/12", {"number": 12, "state": "open"})
actions = Actions(config, Kube(transport), lambda repo: github.client(), "claude-orchestrator")
repository = config.repository("example/repository")
failures = 0
for action, kind, namespace, name, want in [
    ("restart", "Deployment", "voters", "web", 200),
    ("reconcile", "Kustomization", "voters", "voters", 200),
    ("reconcile", "GitRepository", "voters", "voters", 200),
    ("force", "HelmRelease", "voters", "otel", 200),
    ("suspend", "Kustomization", "voters", "voters", 200),
    ("suspend", "Kustomization", "voters", "voters", 409),
    ("resume", "Kustomization", "voters", "voters", 200),
    ("resume", "HelmRelease", "voters", "held", 409),
    ("delete", "Pod", "voters", "web-1-abc", 200),
    ("delete", "Job", "voters", "migrate", 200),
    ("delete", "Pod", "voters", "lone", 403),
    ("delete", "Pod", "flux-system", "controller-abc", 403),
    ("reconcile", "Kustomization", "flux-system", "apps", 403),
    ("uninstall-without-hooks", "HelmRelease", "voters", "otel", 409),
    ("uninstall-without-hooks", "HelmRelease", "voters", "stuck", 200),
    ("uninstall-without-hooks", "HelmRelease", "voters", "stuck", 409),
    ("uninstall-without-hooks", "HelmRelease", "voters", "bare", 200),
    ("delete-custom-resources", "HelmRelease", "voters", "otel", 409),
    # Issue #164: refused while its custom resources are there, checked by dry runs of their deletes, which change
    # nothing, and still while its finalizer holds one
    ("uninstall-without-hooks", "HelmRelease", "voters", "operator", 409),
    ("delete-custom-resources", "HelmRelease", "voters", "operator", 200),
    ("uninstall-without-hooks", "HelmRelease", "voters", "operator", 409),
    # Issue #242
    ("delete-orphaned", "PushSecret", "voters", "orphan", 200),
    ("delete-orphaned", "Job", "voters", "hook", 200),
    ("delete-orphaned", "PushSecret", "voters", "live", 409),
    ("delete-orphaned", "PushSecret", "voters", "pushed", 403),
    ("delete-orphaned", "PushSecret", "voters", "unlabelled", 403),
    ("delete-orphaned", "PushSecret", "voters", "owned", 403),
    ("delete-orphaned", "PushSecret", "flux-system", "orphan", 403),
]:
    status, answer = actions.handle(repository, "12", json.dumps(
        {"action": action, "kind": kind, "namespace": namespace, "name": name, "reason": "the admission test"}
    ).encode())
    ok = status == want
    print(f"{'ok' if ok else 'FAIL'}: {action} {kind} {namespace}/{name}: {status} {answer['message']}")
    failures += not ok
sys.exit(1 if failures else 0)
PY
(cd "${IMAGE_DIR}" && "${PYTHON}" -I -c 'import sys; sys.path.insert(0, "."); sys.argv = sys.argv[1:]; exec(open(sys.argv[0]).read())' \
    "${work}/actions.py" "https://127.0.0.1:${api_port}" "${sa_token}") || fail "the server's actions weren't all let through"

# What the actions did, and nothing more
[[ -n "$(k get deployment web -n voters -o jsonpath='{.spec.template.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}')" ]] ||
    fail "the restart didn't set restartedAt"
[[ "$(k get deployment web -n voters -o jsonpath='{.spec.replicas} {.spec.template.metadata.annotations.prometheus\.io/scrape}')" == "2 true" ]] ||
    fail "the restart changed something else"
[[ "$(k get kustomization voters -n voters -o jsonpath='{.spec.suspend} {.metadata.annotations.owner}')" == "false platform" ]] ||
    fail "the suspend and resume didn't leave the Kustomization resumed, with its other annotations"
[[ -n "$(k get helmrelease otel -n voters -o jsonpath='{.metadata.annotations.reconcile\.fluxcd\.io/forceAt}')" ]] ||
    fail "force didn't set forceAt"
k get pod web-1-abc -n voters > /dev/null 2>&1 && fail "the owned pod wasn't deleted"
[[ "$(k get helmrelease stuck -n voters -o jsonpath='{.spec.uninstall.disableHooks} {.spec.uninstall.timeout} {.spec.values.replicas} {.metadata.finalizers[0]}')" == "true 5m 1 finalizers.fluxcd.io" ]] ||
    fail "uninstall-without-hooks didn't set only disableHooks: $(k get helmrelease stuck -n voters -o jsonpath='{.spec} {.metadata.finalizers}')"
[[ -n "$(k get helmrelease stuck -n voters -o jsonpath='{.metadata.annotations.reconcile\.fluxcd\.io/requestedAt}')" ]] ||
    fail "uninstall-without-hooks didn't request a reconcile"
[[ "$(k get helmrelease bare -n voters -o jsonpath='{.spec.uninstall.disableHooks} {.spec.uninstall.deletionPropagation} {.spec.values.replicas}')" == "true background 1" ]] ||
    fail "uninstall-without-hooks on a HelmRelease without spec.uninstall didn't set only disableHooks and the CRD's default: $(k get helmrelease bare -n voters -o jsonpath='{.spec}')"
k get pod lone -n voters > /dev/null 2>&1 || fail "the pod nothing recreates was deleted"
k get vmsingle vm -n voters > /dev/null 2>&1 && fail "delete-custom-resources didn't delete the release's VMSingle"
[[ "$(k get helmrelease operator -n voters -o jsonpath='{.spec.uninstall.disableHooks}')" == "" ]] ||
    fail "uninstall-without-hooks went ahead while the release's VMSingle its finalizer holds was there"
[[ -n "$(k get vmsingle held -n voters -o jsonpath='{.metadata.deletionTimestamp}')" ]] ||
    fail "delete-custom-resources didn't delete the release's VMSingle its finalizer holds"
k get deployment web -n voters > /dev/null 2>&1 || fail "delete-custom-resources deleted a Deployment in the inventory"
k get vmsingle unlabelled -n voters > /dev/null 2>&1 || fail "delete-custom-resources deleted a VMSingle not in the inventory"
k get pushsecret orphan -n voters > /dev/null 2>&1 && fail "delete-orphaned didn't delete the orphaned PushSecret"
k get job hook -n voters > /dev/null 2>&1 && fail "delete-orphaned didn't delete the orphaned Job"
k get pushsecret live -n voters > /dev/null 2>&1 || fail "delete-orphaned deleted a PushSecret whose HelmRelease exists"
k get pushsecret pushed -n voters > /dev/null 2>&1 || fail "delete-orphaned deleted a PushSecret with deletionPolicy Delete"
k get pushsecret owned -n voters > /dev/null 2>&1 || fail "delete-orphaned deleted a PushSecret with an owner"

echo "--- everything else, as its ServiceAccount, is refused"
# refused <description> <kubectl arguments>: the ServiceAccount's request must fail, by RBAC or by one of the policy's
# rules, not an expression that errors, which would refuse everything
function refused() {
    local description="$1"
    shift
    if as_sa "$@" > "${work}/out" 2>&1; then
        fail "${description} was allowed: $(head -c 300 "${work}/out")"
    elif grep -q "resulted in error" "${work}/out"; then
        # Refused, but by an expression that failed to evaluate, not by the rule
        fail "${description}: an expression errored: $(head -c 400 "${work}/out")"
    else
        echo "ok: ${description} refused, $(grep -oE 'ValidatingAdmissionPolicy|forbidden' "${work}/out" | head -1)"
    fi
}
refused "a replicas change" patch deployment web -n voters --type merge -p '{"spec":{"replicas":0}}'
refused "an image change" patch deployment web -n voters --type json \
    -p '[{"op":"replace","path":"/spec/template/spec/containers/0/image","value":"evil:1"}]'
refused "another pod template annotation" patch deployment web -n voters --type merge \
    -p '{"spec":{"template":{"metadata":{"annotations":{"prometheus.io/scrape":"false"}}}}}'
refused "a pod template label" patch deployment web -n voters --type merge \
    -p '{"spec":{"template":{"metadata":{"labels":{"extra":"x"}}}}}'
refused "a restart with a replicas change" patch deployment web -n voters --type merge \
    -p '{"spec":{"replicas":5,"template":{"metadata":{"annotations":{"kubectl.kubernetes.io/restartedAt":"now"}}}}}'
refused "a Deployment label" patch deployment web -n voters --type merge -p '{"metadata":{"labels":{"app":"x"}}}'
refused "a Deployment annotation" patch deployment web -n voters --type merge -p '{"metadata":{"annotations":{"team":"x"}}}'
refused "a finalizer" patch deployment web -n voters --type merge -p '{"metadata":{"finalizers":["example.com/x"]}}'
refused "a scale" scale deployment web -n voters --replicas 0
refused "a Kustomization's prune" patch kustomization voters -n voters --type merge -p '{"spec":{"prune":false}}'
refused "a Kustomization's path" patch kustomization voters -n voters --type merge -p '{"spec":{"path":"./other"}}'
refused "a suspend with a path change" patch kustomization voters -n voters --type merge \
    -p '{"spec":{"suspend":true,"path":"./other"}}'
refused "another Kustomization annotation" patch kustomization voters -n voters --type merge \
    -p '{"metadata":{"annotations":{"owner":"x"}}}'
refused "removing an annotation" patch kustomization voters -n voters --type json \
    -p '[{"op":"remove","path":"/metadata/annotations/owner"}]'
refused "a HelmRelease's values" patch helmrelease otel -n voters --type merge -p '{"spec":{"values":{"replicas":9}}}'
refused "a live HelmRelease's disableHooks" patch helmrelease otel -n voters --type merge \
    -p '{"spec":{"uninstall":{"disableHooks":true}}}'
refused "a deleting HelmRelease's disableHooks false" patch helmrelease leaving -n voters --type merge \
    -p '{"spec":{"uninstall":{"disableHooks":false}}}'
refused "a deleting HelmRelease's uninstall timeout" patch helmrelease leaving -n voters --type merge \
    -p '{"spec":{"uninstall":{"disableHooks":true,"timeout":"1s"}}}'
refused "a deleting HelmRelease's new uninstall deletionPropagation" patch helmrelease leaving -n voters --type merge \
    -p '{"spec":{"uninstall":{"disableHooks":true,"deletionPropagation":"foreground"}}}'
refused "a deleting HelmRelease's new uninstall keepHistory" patch helmrelease leaving -n voters --type merge \
    -p '{"spec":{"uninstall":{"disableHooks":true,"keepHistory":true}}}'
refused "a deleting HelmRelease's defaulted deletionPropagation" patch helmrelease stuck -n voters --type merge \
    -p '{"spec":{"uninstall":{"deletionPropagation":"orphan"}}}'
refused "a deleting HelmRelease's uninstall keepHistory" patch helmrelease stuck -n voters --type merge \
    -p '{"spec":{"uninstall":{"keepHistory":true}}}'
refused "removing a deleting HelmRelease's uninstall timeout" patch helmrelease stuck -n voters --type json \
    -p '[{"op":"remove","path":"/spec/uninstall/timeout"}]'
refused "removing a deleting HelmRelease's spec.uninstall" patch helmrelease stuck -n voters --type json \
    -p '[{"op":"remove","path":"/spec/uninstall"}]'
refused "a deleting HelmRelease's values with disableHooks" patch helmrelease leaving -n voters --type merge \
    -p '{"spec":{"values":{"replicas":9},"uninstall":{"disableHooks":true}}}'
refused "removing a deleting HelmRelease's finalizer" patch helmrelease stuck -n voters --type merge \
    -p '{"metadata":{"finalizers":null}}'
refused "a GitRepository's url" patch gitrepository voters -n voters --type merge -p '{"spec":{"url":"https://evil.example.com"}}'
refused "a suspend in flux-system" patch kustomization apps -n flux-system --type merge -p '{"spec":{"suspend":true}}'
refused "a restart in flux-system" patch kustomization apps -n flux-system --type merge \
    -p '{"metadata":{"annotations":{"reconcile.fluxcd.io/requestedAt":"now"}}}'
refused "deleting a pod nothing recreates" delete pod lone -n voters --wait=false
refused "deleting an owned pod in flux-system" delete pod controller-abc -n flux-system --wait=false
refused "deleting a Flux-labelled Secret" delete secret creds -n voters --wait=false
refused "deleting a Flux-labelled PVC" delete pvc data -n voters --wait=false
refused "deleting a Kustomization" delete kustomization voters -n voters --wait=false
refused "deleting a HelmRelease" delete helmrelease otel -n voters --wait=false
refused "deleting a Helm-labelled HelmRelease" delete helmrelease labelled -n voters --wait=false
refused "deleting a custom resource that isn't a release's" delete vmsingle unlabelled -n voters --wait=false
refused "deleting a release's custom resource in flux-system" delete vmsingle system -n flux-system --wait=false
refused "deleting every release custom resource" delete vmsingles --all -n voters --wait=false
refused "deleting a CRD" delete crd vmsingles.operator.victoriametrics.com --wait=false
refused "reading a custom resource" get vmsingle unlabelled -n voters
refused "deleting a Namespace" delete namespace voters --wait=false
refused "deleting a PushSecret whose deletionPolicy deletes the value" delete pushsecret pushed -n voters --wait=false
refused "deleting a PushSecret without Flux's labels" delete pushsecret unlabelled -n voters --wait=false
refused "reading a Secret through a PushSecret's RBAC" get secrets -n voters
# The scheduler's read-only RBAC lists pods, issue #204, so kubectl can list them and delete each in turn: the policy
# still refuses those nothing would recreate. A server dry run, so the owned pod it allows is still there for the
# checks below
refused "deleting every pod" delete pods --all -n voters --wait=false --dry-run=server
refused "creating a pod" run evil -n voters --image evil:1
refused "reading a Secret" get secret creds -n voters
# The alert context bundle's read-only RBAC, issue #251: events, HelmReleases and Kustomizations, and pods' logs only
# in its logNamespaces, and no more, whatever it is bound with
refused "listing Secrets everywhere" get secrets -A
refused "reading a ConfigMap" get configmaps -n voters
for check in "get pods --subresource=log -n voters" "list events -A" "list helmreleases.helm.toolkit.fluxcd.io -A" \
    "list kustomizations.kustomize.toolkit.fluxcd.io -A" "list pods -A"; do
    # shellcheck disable=SC2086 # the words are kubectl's arguments
    [[ "$(as_sa auth can-i ${check} 2> /dev/null)" == yes ]] || fail "the context bundle can't ${check}"
done
for check in "get secrets -n voters" "list secrets -A" "get configmaps -n voters" "list configmaps -A" \
    "create events -n voters" "watch events -n voters" "get nodes --subresource=proxy" "create pods --subresource=exec -n voters" \
    "get pods --subresource=log -n flux-system" "get pods --subresource=log -n claude-orchestrator" \
    "get pods --subresource=log -A"; do
    # shellcheck disable=SC2086 # the words are kubectl's arguments
    [[ "$(as_sa auth can-i ${check} 2> /dev/null)" == no ]] || fail "the server's ServiceAccount can ${check}"
done
refused "updating a Deployment" replace -f <(k get deployment web -n voters -o yaml | sed 's/replicas: 2/replicas: 4/')
k get pod lone -n voters > /dev/null 2>&1 || fail "the pod nothing recreates is gone"
k get secret creds -n voters > /dev/null 2>&1 || fail "the Secret is gone"
k get pvc data -n voters > /dev/null 2>&1 || fail "the PVC is gone"
k get vmsingle unlabelled -n voters > /dev/null 2>&1 || fail "the custom resource that isn't a release's is gone"
k get vmsingle system -n flux-system > /dev/null 2>&1 || fail "the custom resource in flux-system is gone"
k get helmrelease labelled -n voters > /dev/null 2>&1 || fail "the Helm-labelled HelmRelease is gone"
k get pushsecret pushed -n voters > /dev/null 2>&1 || fail "the PushSecret with deletionPolicy Delete is gone"
k get pushsecret unlabelled -n voters > /dev/null 2>&1 || fail "the PushSecret without Flux's labels is gone"
refused "deleting a Certificate, which the default config doesn't allow" delete certificate web -n voters --dry-run=server

echo "--- a config.actions.allowed of its own, issue #166"
cat > "${work}/custom.yaml" <<'VALUES'
config:
  actions:
    enabled: true
    kinds:
      Certificate: {api: /apis/cert-manager.io/v1, plural: certificates, aliases: [cert]}
    allowed:
      restart: [Deployment]
      delete: [Pod, Certificate]
      suspend: []
      resume: []
      uninstall-without-hooks: null
      delete-custom-resources: null
      delete-orphaned: null
  repositories:
    - repo: example/repository
      namespace: claude-example-repository
VALUES
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/custom.yaml" |
    yq 'select(.kind == "ClusterRole" or .kind == "ValidatingAdmissionPolicy")' > "${work}/custom-policy.yaml"
k apply -f "${work}/custom-policy.yaml" > /dev/null || fail "the custom config's RBAC and admission policy don't apply"
for _ in $(seq 20); do
    [[ "$(k get validatingadmissionpolicy "${vap}" -o jsonpath='{.status.observedGeneration}')" == 2 ]] && break
    sleep 0.5
done
type_errors="$(k get validatingadmissionpolicy "${vap}" -o jsonpath='{.status.typeChecking.expressionWarnings}')"
[[ -z "${type_errors}" ]] || fail "the custom config's admission policy doesn't type check: ${type_errors}"
# Wait for the new policy: a suspend, which it turned off, refused by the policy, as the RBAC still allows the patch
effective=false
for _ in $(seq 60); do
    as_sa patch helmrelease otel -n voters --type merge -p '{"spec":{"suspend":true}}' --dry-run=server \
        > "${work}/probe" 2>&1 || true
    if grep -q "ValidatingAdmissionPolicy" "${work}/probe"; then
        effective=true
        break
    fi
    sleep 0.5
done
[[ "${effective}" == true ]] || fail "the custom config's admission policy never took effect"
as_sa delete certificate web -n voters --dry-run=server > "${work}/out" 2>&1 ||
    fail "deleting a Flux-labelled Certificate, which the custom config adds, was refused: $(head -c 300 "${work}/out")"
as_sa delete pod web-2-abc -n voters --dry-run=server > "${work}/out" 2>&1 ||
    fail "deleting an owned pod was refused: $(head -c 300 "${work}/out")"
as_sa annotate kustomization voters -n voters --overwrite reconcile.fluxcd.io/requestedAt=custom --dry-run=server \
    > "${work}/out" 2>&1 || fail "a reconcile, still on, was refused: $(head -c 300 "${work}/out")"
as_sa patch deployment web -n voters --type merge --dry-run=server \
    -p '{"spec":{"template":{"metadata":{"annotations":{"kubectl.kubernetes.io/restartedAt":"custom"}}}}}' \
    > "${work}/out" 2>&1 || fail "a restart of a Deployment, still on, was refused: $(head -c 300 "${work}/out")"
refused "a suspend, turned off" patch kustomization voters -n voters --type merge -p '{"spec":{"suspend":true}}'
refused "a resume, turned off" patch helmrelease held -n voters --type merge -p '{"spec":{"suspend":false}}'
refused "uninstall-without-hooks, turned off" patch helmrelease leaving -n voters --type merge \
    -p '{"spec":{"uninstall":{"disableHooks":true}}}'
refused "deleting a Job, no longer in delete" delete job report -n voters --wait=false
refused "deleting a release's custom resource, delete-custom-resources turned off" delete vmsingle spare -n voters \
    --dry-run=server
refused "deleting an orphaned PushSecret, delete-orphaned turned off" delete pushsecret spare-orphan -n voters \
    --dry-run=server
refused "deleting a Flux-labelled Secret" delete secret creds -n voters --wait=false
k get certificate web -n voters > /dev/null 2>&1 || fail "the Certificate is gone after a dry run"
k get job report -n voters > /dev/null 2>&1 || fail "the Job is gone"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "claude-orchestrator admission checks passed"
