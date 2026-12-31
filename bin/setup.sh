#!/usr/bin/env bash

# Utility setting local kubernetes cluster
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--kind] [--target <type>] [--tofu-controller] [--no-wait] [--allow-stale]" >&2
    echo "This script will initialize the cluster referenced by the current context, or a kind cluster if --kind is specified" >&2
    echo "OpenShift Local (crc) clusters are detected from the current context and set up by crc-setup.sh" >&2
    echo "  --debug: emmit debugging information" >&2
    echo "  --kind: create a kind cluster and use it, config from resources/kind.yaml in the" >&2
    echo "          current repository if present, otherwise the default in ${GITHUB_GLOBAL_CONFIG_REPO:-mac-k8s}" >&2
    echo "          see kind-cluster.sh --help for kind configuration options" >&2
    echo "  --target <type>: use the cluster to create and manage a target cluster, type eks is supported" >&2
    echo "          without --target no target cluster is deployed, local-cluster/flux/target-deploy.yaml written by" >&2
    echo "          an earlier --target is removed, unless the cluster has the target's Terraform objects" >&2
    echo "          eks: tofu-controller creates an EKS cluster, see eks-target.sh. The target cluster's" >&2
    echo "          configuration is in the cluster config repo target-cluster folder. Once its Claude agent runner" >&2
    echo "          scale sets are ready, the RUNNER_PREFIX organisation variables are set to aws, see runner-prefix.sh" >&2
    echo "  --tofu-controller: deploy tofu-controller, local-cluster/flux/tofu-controller.yaml, without a target, as" >&2
    echo "          TOFU_CONTROLLER=true does. It is also deployed with --target, or when the cluster's apps.yaml has" >&2
    echo "          an app with infra, e.g. New Relic's Terraform. Otherwise an earlier tofu-controller.yaml is removed," >&2
    echo "          unless the cluster has Terraform objects. EKS clusters deploy it from their core" >&2
    echo "  --no-wait: do not wait for flux to be ready" >&2
    echo "  --allow-stale: don't fail when the cluster repository is behind origin/GITHUB_MGMT_BRANCH, or has" >&2
    echo "          uncommitted apps.yaml changes, or the mac-k8s checkout is behind origin/main, e.g. offline" >&2
}

function args()
{
  wait=1
  debug_str=""
  cluster_type=""
  target=""
  export CLUSTER_TYPE="${CLUSTER_TYPE:-k8s}"
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";;
          "--kind") cluster_type="kind";;
        "--target") (( arg_index+=1 )); target="${arg_list[${arg_index}]:-}"
                    if [ -z "$target" ]; then echo "--target needs a type" >&2; usage; exit 1; fi;;
"--tofu-controller") export TOFU_CONTROLLER=true;;
          "--no-wait") wait=0;;
    "--allow-stale") export ALLOW_STALE=true;;
               "-h") usage; exit;;
           "--help") usage; exit;;
               "-?") usage; exit;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit
           fi;
           break;;
    esac
    (( arg_index+=1 ))
  done
}

args "$@"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
source $SCRIPT_DIR/envs.sh
source $SCRIPT_DIR/lib.sh
# Sibling scripts are run from SCRIPT_DIR, not PATH, so an older mac-k8s bin on PATH is never used, issue #212
print_scripts_commit setup.sh

# The Vault settings are checked before the cluster is changed. The external Vault cluster ID defaults from
# CLUSTER_NAME, so it is needed now, otherwise the default is set below once crc clusters have been detected, as the
# default cluster name starts with the cluster type
if [[ "${EXTERNAL_VAULT}" == "true" ]]; then
  export CLUSTER_NAME="${CLUSTER_NAME:-$(default_cluster_name)}"
fi
configure_vault_environment
if [[ "${EXTERNAL_VAULT}" == "true" ]]; then
  # Fails if there is no valid external Vault session, e.g. vault login has not been run
  vault token lookup >/dev/null
fi

check_mgmt_branch
# The scripts write Vault policies and roles from apps.yaml and themselves, fail rather than write stale ones.
# ALLOW_STALE, from --allow-stale, is exported, so deploy-apps.sh, which checks again, gets it too
check_checkouts_current

if [ -n "$target" ]; then
  if [ ! -f $SCRIPT_DIR/${target}-target.sh ]; then
    echo "Target cluster type: ${target}, not supported" >&2
    exit 1
  fi
  if [ "$CLUSTER_TYPE" != "k8s" ]; then
    echo "--target needs a kind or Docker Kubernetes cluster, CLUSTER_TYPE is ${CLUSTER_TYPE}" >&2
    exit 1
  fi
fi

if [ "$target" == "eks" ] && [ "$wait" == "1" ]; then
  # runner-prefix.sh sets RUNNER_PREFIX once the EKS cluster is ready, its gh login is checked now, logging in if needed,
  # so the prompt comes before the cluster is built rather than at the end
  $SCRIPT_DIR/runner-prefix.sh $debug_str --check || \
    echo "gh can't set RUNNER_PREFIX on every organisation, setting it may fail once the EKS cluster is ready" >&2
fi

# The environment is not dumped with --debug, it has the Vault token and GitHub credentials

# Create a CA Certificate, used by cert-manager to issue ingress certificates and as the kind cluster CA. EKS target
# clusters use the same CA, so their ingress certificates are trusted on this machine too
if [[ "$CLUSTER_TYPE" == "k8s" || "$CLUSTER_TYPE" == "eks" ]]; then

  if [ -f resources/CA.cer ]; then
    echo "Certificate Authority already exists"
  else
    $SCRIPT_DIR/ca-cert.sh $debug_str
    commit_and_push "add CA certificate" resources/CA.cer
  fi
  # cert-manager fails to issue certificates if CA.key is not CA.cer's private key, CA.key is not in git
  if [ "$(openssl x509 -in resources/CA.cer -noout -pubkey | openssl sha256)" != \
       "$(openssl pkey -in resources/CA.key -pubout 2>/dev/null | openssl sha256)" ]; then
    echo "resources/CA.key is missing or is not the private key of resources/CA.cer" >&2
    echo "Restore the CA.key matching CA.cer, or remove CA.cer to create a new CA with ca-cert.sh" >&2
    exit 1
  fi
fi

if [ "$cluster_type" == "kind" ]; then
  $SCRIPT_DIR/kind-cluster.sh $debug_str
  kubectl config use-context "kind-${KIND_CLUSTER_NAME:-local}"
fi

ensure_namespace flux-system

if [ -n "$target" ]; then
  # Writes the target's Flux files to local-cluster/flux, committed and pushed with the cluster config below
  $SCRIPT_DIR/${target}-target.sh $debug_str
else
  # Without --target no target cluster is deployed, the Flux files an earlier setup.sh --target wrote are removed,
  # unless the cluster already has the target's Terraform objects
  remove_target_deploy "${target_path}/flux"
fi

# tofu-controller applies the target's Terraform objects and the apps' infra, e.g. New Relic's Terraform, see
# resources/tofu-controller-deploy.yaml. EKS clusters deploy it from their core, local-cluster/core/charts/eks
if [ "$CLUSTER_TYPE" != "eks" ]; then
  tofu_controller="${TOFU_CONTROLLER:-false}"
  if [ -n "$target" ] || [ "$(apps_have_infra "${target_path}/apps/inputs/apps.yaml")" == "true" ]; then
    tofu_controller=true
  fi
  tofu_controller_deploy "${target_path}/flux" "${tofu_controller}"
fi

if [ "$CLUSTER_TYPE" != "k8s" ]; then
  if [ -f $SCRIPT_DIR/${CLUSTER_TYPE}-setup.sh ]; then
    $SCRIPT_DIR/${CLUSTER_TYPE}-setup.sh $debug_str
  else
    echo "Cluster type: ${CLUSTER_TYPE}, not supported"  >&2
    exit 1
  fi
  if [ "$CLUSTER_TYPE" == "eks" ]; then
    export FLUX_CLUSTER_TYPE=kubernetes
    # Traefik serves the nginx IngressClass, using its ingress-nginx annotations, see core/charts/k8s/traefik
    export INGRESS_CLASS_NAME=nginx
    # The ingress load balancer is internet facing, only this machine's public IP address can reach it by default. It
    # is looked up each time, so a changed address is put in cluster-config.yaml
    if [ -z "${INGRESS_SOURCE_RANGES:-}" ]; then
      set_public_ip_cidr
      export INGRESS_SOURCE_RANGES="${PUBLIC_IP_CIDR}"
    fi
    echo "Ingress source ranges: ${INGRESS_SOURCE_RANGES}"
    # The ingress domain, <Elastic IP address>.sslip.io, and the load balancer's settings
    eks_target_env
    eks_ingress_env
    export VAULT_ADDR="https://vault.${local_dns}"
    echo "Ingress domain: ${local_dns}"
  fi
  if [ "$CLUSTER_TYPE" == "osc" ]; then
    # OpenShift hosted (osc): render flux with cluster.type openshift so the operator omits the
    # hardcoded fsGroup:1337 securityContext that restricted-v2 rejects (see resources/flux-instance.yaml)
    export FLUX_CLUSTER_TYPE=openshift
    export vaultIngress="-ingress"
    # Ingress class for app ingresses, see cluster-config ingressClassName
    export INGRESS_CLASS_NAME=openshift-default
  fi
else
  check_dns
  if [ "$cluster_type" != "kind" ] && \
    [ "$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)" == "https://api.crc.testing:6443" ]; then
    # OpenShift Local (crc) clusters, detected from the current context's api server, are set up by crc-setup.sh
    export CLUSTER_TYPE="crc"
    $SCRIPT_DIR/crc-setup.sh $debug_str
    export FLUX_CLUSTER_TYPE=openshift
    export vaultIngress="-ingress"
    # Ingress class for app ingresses, see cluster-config ingressClassName
    export INGRESS_CLASS_NAME=openshift-default
  else
    # K8s
    echo "Waiting for cluster to be ready"
    kubectl wait --for=condition=Available  -n kube-system deployment coredns
    export FLUX_CLUSTER_TYPE=kubernetes
    export INGRESS_CLASS_NAME=nginx
  fi
fi

# Cluster settings used by the core addon charts, see resources/cluster-config.yaml
# kind clusters run the ingress controller, Traefik, on the control-plane node, binding the host ports kind maps to the host
export KIND_CLUSTER=false
if [[ "$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}')" == kind://* ]]; then
  export KIND_CLUSTER=true
  # The idle Flux controllers' CPU request, see resources/flux-instance.yaml
  export FLUX_IDLE_CONTROLLER_CPU_REQUEST="${FLUX_IDLE_CONTROLLER_CPU_REQUEST:-25m}"
fi
# metrics-server can only verify kubelet serving certificates if they are signed by the cluster CA, see kind metrics extra
kubelet_config="$(kubectl get configmap -n kube-system kubelet-config -o jsonpath='{.data.kubelet}' 2>/dev/null || true)"
if [[ "${kubelet_config}" != *"serverTLSBootstrap: true"* ]]; then
  export KUBELET_INSECURE_TLS=true
fi

# Persistent volumes, i.e. the Flux source-controller and vault, use the cluster's default storage class
export STORAGE_CLASS="$(kubectl get storageclass -o jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}')"
if [ -z "${STORAGE_CLASS}" ]; then
  echo "The cluster has no default storage class" >&2
  exit 1
fi
echo "Storage class: ${STORAGE_CLASS}"

export CLUSTER_NAME="${CLUSTER_NAME:-$(default_cluster_name)}"
echo "Cluster name: ${CLUSTER_NAME}"

# The ingress controller's cluster IP is only known once Flux has deployed it, it is set further down. If the cluster
# has been set up before use the current value, so cluster-config.yaml is not changed and committed if nothing else has
if [ -z "${CLUSTER_IP:-}" ] && kubectl get configmap cluster-config -n flux-system >/dev/null 2>&1; then
  export CLUSTER_IP="$(kubectl get configmap cluster-config -n flux-system -o jsonpath='{.data.clusterIP}')"
fi

# ConfigMap holding the CA that issued vault's server certificate, trusted by the External Secrets SecretStores,
# see local-cluster/templates/namespace/vault.yaml. OpenShift creates the openshift-service-ca.crt ConfigMap in
# every namespace, setup.sh creates local-ca in the addon namespaces and the apps ResourceSet copies it
if [[ "${CLUSTER_TYPE}" == "osc" ]]; then
  # The external Vault's corporate certificate, OpenShift injects the trusted CA bundle into corp-ca, see proxy_cert
  export VAULT_CA_CONFIGMAP=corp-ca
  export VAULT_CA_KEY=ca-bundle.crt
elif [[ "${CLUSTER_TYPE}" == "crc" ]]; then
  export VAULT_CA_CONFIGMAP=openshift-service-ca.crt
  export VAULT_CA_KEY=service-ca.crt
else
  export VAULT_CA_CONFIGMAP=local-ca
  export VAULT_CA_KEY=CA.cer
fi

# The flux-system SecretStore's corp-ca ConfigMap, proxy_cert creates it in the other namespaces
if [[ "${CLUSTER_TYPE}" == "osc" ]]; then
  kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: corp-ca
  namespace: flux-system
  labels:
    config.openshift.io/inject-trusted-cabundle: "true"
EOF
fi

# The target cluster's ingress domain, for the cluster running tofu-controller's apps, see resources/cluster-config.yaml
if [ "$CLUSTER_TYPE" == "eks" ]; then
  export TARGET_DNS_SUFFIX=""
else
  TARGET_DNS_SUFFIX="$(target_dns_suffix)"
  export TARGET_DNS_SUFFIX
fi

export namespace=flux-system
# The FluxInstance syncs the cluster's folder in the cluster repository, see resources/flux-instance.yaml
export FLUX_SYNC_PATH="${target_path#./}/flux"
mkdir -p ${target_path}/flux
cat $(local_or_global resources/flux.yaml) | envsubst > ${target_path}/flux/flux.yaml
cat $(local_or_global resources/cluster-config.yaml) | envsubst > ${target_path}/flux/cluster-config.yaml
if [ "$CLUSTER_TYPE" == "eks" ]; then
  # Settings for Terraform objects deployed to the cluster, see resources/eks-tf-config.yaml
  tf_backend_env
  cat $(local_or_global resources/eks-tf-config.yaml) | envsubst > ${target_path}/flux/tf-config.yaml
fi
# Includes the target cluster files written by <target>-target.sh, if setup.sh --target was used, or the removal of
# target-deploy.yaml if it wasn't, and tofu-controller.yaml or its removal
commit_and_push "update cluster config" ${target_path}/flux

b64w=""

combined_ca_certs

if [[ "$CLUSTER_TYPE" == "k8s" || "$CLUSTER_TYPE" == "crc" || "$CLUSTER_TYPE" == "eks" ]]; then
  # Install CA Certificate secret so Cert Manager can issue certificates using our CA

  ensure_namespace cert-manager
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ca-key-pair
  namespace: cert-manager
data:
  tls.crt: $(base64 ${b64w} -i resources/CA.cer)
  tls.key: $(base64 ${b64w} -i resources/CA.key)
EOF
  export CA_CERT="$(cat resources/CA.cer)"
fi

namespace_list=$(local_or_global resources/${CLUSTER_TYPE:-k8s}-local-ca-namespaces.txt)
for nameSpace in $(cat $namespace_list); do
  export nameSpace
  ensure_namespace ${nameSpace}
  if [[ "$CLUSTER_TYPE" == "k8s" || "$CLUSTER_TYPE" == "crc" || "$CLUSTER_TYPE" == "eks" ]]; then
    # Add CA Certificates to namespaces where it is required
    kubectl create configmap local-ca -n ${nameSpace} --from-file=resources/CA.cer --dry-run=client -o yaml >/tmp/ca.yaml
    kubectl apply -f /tmp/ca.yaml
  fi
  add_mirror_image_pull_secret  ${nameSpace}
  proxy_cert  ${nameSpace}
done

if [[ "${CLUSTER_TYPE}" == "crc" || "${CLUSTER_TYPE}" == "osc" ]]; then
  kubectl label namespace vault --overwrite pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged pod-security.kubernetes.io/warn=privileged
fi

kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: flux-system
  namespace: flux-system
data:
  username: $(echo -n "git" | base64 ${b64w})
  password: $(echo -n "$GITHUB_TOKEN_GITOPS_READ" | base64 ${b64w})
EOF

# OpenShift Local (crc) installs the flux operator from OperatorHub, see crc-setup.sh
if [[ "${CLUSTER_TYPE}" != "crc" && "${CLUSTER_TYPE}" != "osc" ]]; then
  # Installed once the flux-system ConfigMaps and image pull secret it uses exist, the chart is pulled from the mirror
  # if CORP_MIRROR is set
  if [[ -n "${CORP_MIRROR:-}" && -n "${CORP_MIRROR_USER:-}" ]]; then
    echo -n "${CORP_MIRROR_TOKEN:-}" | helm registry login ${CORP_MIRROR} --username ${CORP_MIRROR_USER} --password-stdin
  fi
  # A CORP_REGISTRY that serves charts, if it is not the same host as the mirror, which is logged in to above
  if [[ -n "${CORP_REGISTRY:-}" && "${CORP_REGISTRY}" != "${CORP_MIRROR:-}" && -n "${CORP_REGISTRY_USER:-}" ]]; then
    echo -n "${CORP_REGISTRY_TOKEN:-}" | helm registry login ${CORP_REGISTRY} --username ${CORP_REGISTRY_USER} --password-stdin
  fi
  helm upgrade --install flux-operator oci://${CORP_MIRROR:-ghcr.io}/controlplaneio-fluxcd/charts/flux-operator --namespace flux-system \
    --values "$(flux_operator_values /tmp/flux-operator-values.yaml)"
fi

cp $(local_or_global resources/flux-instance.yaml) /tmp
# Flux controller patches, the json patch operations are appended to the Deployment patch, then the ServiceAccount patch
if [[ "${CERTS:-false}" == "true" ]]; then
  sed 's/^/          /' ${config_dir}/resources/cert-patch.yaml >> /tmp/flux-instance.yaml
fi
if [[ "${PROXY:-false}" == "true" ]]; then
  sed 's/^/          /' ${config_dir}/resources/proxy-patch.yaml >> /tmp/flux-instance.yaml
fi
if [[ -n "${IMAGE_PULL_SECRET_NAME:-}" ]]; then
  sed 's/^/      /' ${config_dir}/resources/sa-image-patch.yaml >> /tmp/flux-instance.yaml
fi

envsubst < /tmp/flux-instance.yaml | kubectl apply -f -

if [ "$wait" == "1" ]; then
  # The operator installs the Flux CRDs and controllers, then creates the flux-system Kustomization
  wait_for 600 Ready fluxinstance flux flux-system
  echo "Waiting for flux to flux-system Kustomization to be ready"
  flux reconcile kustomization flux-system
  kubectl wait --timeout=5m --for=condition=Ready kustomizations.kustomize.toolkit.fluxcd.io -n flux-system flux-system
fi

if [[ "${CLUSTER_TYPE}" != "crc" && "${CLUSTER_TYPE}" != "osc" ]]; then
  if [ "$wait" == "1" ]; then
    # Wait for ingress controller to start
    echo "Waiting for ingress controller to start"
    wait_for 600 Ready helmreleases.helm.toolkit.fluxcd.io traefik traefik
    sleep 5
  fi
  export CLUSTER_IP=$(kubectl get svc -n traefik traefik -o jsonpath='{.spec.clusterIP}')
else
  export CLUSTER_IP=$(kubectl get svc -n openshift-ingress router-internal-default -o jsonpath='{.spec.clusterIP}')
fi

if [ "$CLUSTER_TYPE" == "eks" ]; then
  # In the VPC, and peered VPCs associated with the private hosted zone, the ingress host names resolve to the load
  # balancer's private IP addresses
  eks_ingress_private_dns
  # Used by the scripts and kubectl sessions in the target cluster's folder
  set_envrc_local_dns "${CLUSTER_ENV_DIR}/.envrc" "${local_dns}"
  # Used by the kind cluster's apps, e.g. otel sends its telemetry to this cluster's VictoriaMetrics and Loki
  set_target_dns_suffix "${local_dns}"
fi

export namespace=flux-system
cat $(local_or_global resources/cluster-config.yaml) | envsubst > ${target_path}/flux/cluster-config.yaml
commit_and_push "update cluster config" ${target_path}/flux/cluster-config.yaml

# Ensure that the git source is updated after pushing to the remote
flux reconcile source git -n flux-system flux-system

if [ "$CLUSTER_TYPE" == "eks" ]; then
  # The core addons only pick up a changed ingress domain at their next interval, apply it now so vault's ingress is
  # updated before vault is initialized through it
  # The core Kustomizations aren't ready until vault is, so the reconciliations are requested rather than waited for
  flux reconcile kustomization -n flux-system flux-system
  for ks in core core-${CLUSTER_TYPE} core-common; do
    kubectl annotate kustomizations.kustomize.toolkit.fluxcd.io -n flux-system ${ks} --overwrite \
      reconcile.fluxcd.io/requestedAt="$(date +%s)" >/dev/null 2>&1 || true
  done
  wait_for_url "${VAULT_ADDR}/v1/sys/health" 900
fi

if [[ "${EXTERNAL_VAULT}" == "true" ]]; then
  # The external Vault's Kubernetes auth mount and policies for this cluster, then the secrets
  "${SCRIPT_DIR}/external-vault-config.sh" $debug_str
  "${SCRIPT_DIR}/secrets.sh" $debug_str
else
  # Wait for vault to start
  while ( true ); do
    echo "Waiting for vault to start"
    set +e
    started="$(kubectl get pod/vault-0 -n vault -o json 2>/dev/null | jq -r '.status.containerStatuses[0].started')"
    set -e
    if [ "$started" == "true" ]; then
      break
    fi
    sleep 5
  done

  if [[ "${CLUSTER_TYPE}" == "crc" ]]; then
    # vault is initialized and unsealed via its route
    echo "Waiting for vault ingress"
    wait_for 600 Ready helmreleases.helm.toolkit.fluxcd.io vault-ingress flux-system
  fi

  sleep 5
  # Initialize vault
  "${SCRIPT_DIR}/vault-init.sh" $debug_str --tls-skip
  "${SCRIPT_DIR}/vault-unseal.sh" $debug_str --tls-skip

  export VAULT_TOKEN="$(jq -r '.root_token' ${VAULT_INIT_FILE})"
  # External Secrets uses Kubernetes auth, the root token is no longer stored in the cluster
  kubectl delete secret vault-token -n vault --ignore-not-found

  "${SCRIPT_DIR}/vault-secrets-config.sh" $debug_str --tls-skip

  "${SCRIPT_DIR}/secrets.sh" $debug_str --tls-skip
fi

if [[ "${CLUSTER_TYPE}" == "crc" ]]; then
  # Wait for the cluster logging operator to be installed
  kubectl wait --timeout=2m --for=jsonpath='{.status.phase}'=Active namespace/openshift-logging
  kubectl wait --timeout=5m --for=jsonpath='{.status.state}'=AtLatestKnown subscription.operators.coreos.com/cluster-logging -n openshift-logging
  csv="$(kubectl get subscription.operators.coreos.com/cluster-logging -n openshift-logging -o jsonpath='{.status.installedCSV}')"
  echo "Waiting for cluster logging operator $csv"
  kubectl wait --timeout=10m --for=jsonpath='{.status.phase}'=Succeeded clusterserviceversion/$csv -n openshift-logging
fi

"${SCRIPT_DIR}/deploy-apps.sh" $debug_str

if [ -n "$target" ]; then
  # Loads the target's credentials into Vault, then waits for the target cluster and writes target-cluster/.envrc
  $SCRIPT_DIR/${target}-target.sh $debug_str --tls-skip --finish $( [ "$wait" == "1" ] || echo "--no-wait" )
fi

if [ "$target" == "eks" ]; then
  # Once the EKS cluster's Claude agent runner scale sets, aws-claude-<owner>-<repository>, are ready, jobs run on the
  # EKS cluster's scale sets, see Where the runners run in the README. eks-teardown.sh removes the variable
  target_kubeconfig="${HOME}/.kube/eks-${EKS_CLUSTER_NAME:-${GITHUB_MGMT_REPO}}.yaml"
  if [ "$wait" == "1" ] && [ -f "${target_kubeconfig}" ]; then
    if ! $SCRIPT_DIR/runner-prefix.sh $debug_str --prefix aws --wait "${target_kubeconfig}"; then
      echo "RUNNER_PREFIX has not been set on every organisation, once the EKS cluster's Claude agent runners are ready" >&2
      echo "run runner-prefix.sh --prefix aws" >&2
    fi
  else
    echo "RUNNER_PREFIX is not set, once the EKS cluster's Claude agent runners are ready run runner-prefix.sh --prefix aws"
  fi
fi
