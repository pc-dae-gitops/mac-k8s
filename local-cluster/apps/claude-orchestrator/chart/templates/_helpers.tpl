{{- define "claude-orchestrator.name" -}}claude-orchestrator{{- end -}}

{{- define "claude-orchestrator.labels" -}}
app.kubernetes.io/name: claude-orchestrator
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.imageTag | quote }}
{{- end -}}

{{- define "claude-orchestrator.selector" -}}
app.kubernetes.io/name: claude-orchestrator
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- /* image if set, otherwise the CORP_REGISTRY, else the CORP_MIRROR, else none (Docker Hub), then repository:tag */ -}}
{{- define "claude-orchestrator.image" -}}
{{- if .Values.image -}}
{{- .Values.image -}}
{{- else -}}
{{- $mirror := trimSuffix "/" (dig "corp" "mirrorRegistry" "" .Values.global) -}}
{{- $prefix := default $mirror (trimSuffix "/" (dig "corp" "registry" "" .Values.global)) -}}
{{- if $prefix -}}
{{- printf "%s/%s:%s" $prefix .Values.imageRepository .Values.imageTag -}}
{{- else -}}
{{- printf "%s:%s" .Values.imageRepository .Values.imageTag -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "claude-orchestrator.pullSecret" -}}
{{- default (dig "corp" "imagePullSecretName" "" .Values.global) .Values.imagePullSecretName -}}
{{- end -}}

{{- /* The server's config.json */ -}}
{{- define "claude-orchestrator.config" -}}
{{- $config := deepCopy .Values.config -}}
{{- range $r := $config.repositories -}}
{{- if not (regexMatch "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$" (toString $r.repo)) -}}
{{- fail (printf "config.repositories: %v isn't owner/name" $r.repo) -}}
{{- end -}}
{{- if not $r.namespace -}}
{{- fail (printf "config.repositories: %s has no namespace" $r.repo) -}}
{{- end -}}
{{- end -}}
{{- $actions := $config.actions | default dict -}}
{{- if hasKey $actions "deniedNamespaces" -}}
{{- range (splitList " " (include "claude-orchestrator.mandatoryDeniedNamespaces" $)) -}}
{{- if not (has . ($actions.deniedNamespaces | default list)) -}}
{{- fail (printf "config.actions.deniedNamespaces doesn't name %s, which is always denied, list %s as well as any others" . (include "claude-orchestrator.mandatoryDeniedNamespaces" $)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* Checks config.actions.allowed, as the server does at startup, issue #166 */ -}}
{{- $_ := include "claude-orchestrator.actionsPlan" . -}}
{{- /* Leaves out the config.actions keys a release added while they are the chart's defaults, which the server
applies itself, so an older image the chart is used with, at an imageTag pinned elsewhere, still loads the config, until
someone sets one, issue #183. Releases before 0.10.0 reject config.actions.allowed and kinds */ -}}
{{- if kindIs "map" $config.actions -}}
{{- range $key, $default := (include "claude-orchestrator.newActionDefaults" . | fromYaml) -}}
{{- if and (hasKey $config.actions $key) (eq (toJson (get $config.actions $key)) (toJson $default)) -}}
{{- $_ := unset $config.actions $key -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* The daily review, issue #250, only while it is enabled, so a release before 0.22.0 sees the config it did */ -}}
{{- if not (and (kindIs "map" $config.dailyReview) $config.dailyReview.enabled) -}}
{{- $_ := unset $config "dailyReview" -}}
{{- end -}}
{{- $_ := set $config "dataDir" "/data" -}}
{{- $_ := set $config "listenPort" (int .Values.service.port) -}}
{{- toPrettyJson $config -}}
{{- end -}}

{{- /* The namespaces the recovery actions never touch, as the server works them out: config.actions.deniedNamespaces,
its own namespace and every repository's runner namespace, a CEL list of single-quoted strings, namespace names have
no quotes */ -}}
{{- define "claude-orchestrator.deniedNamespaces" -}}
{{- $denied := list .Release.Namespace -}}
{{- range ((.Values.config.actions | default dict).deniedNamespaces | default list) -}}
{{- $denied = append $denied . -}}
{{- end -}}
{{- range .Values.config.repositories -}}
{{- $denied = append $denied .namespace -}}
{{- end -}}
{{- $quoted := list -}}
{{- range ($denied | uniq | sortAlpha) -}}
{{- $quoted = append $quoted (printf "'%s'" .) -}}
{{- end -}}
[{{ join ", " $quoted }}]
{{- end -}}

{{- define "claude-orchestrator.actionsEnabled" -}}
{{- if and .Values.config.actions .Values.config.actions.enabled -}}true{{- end -}}
{{- end -}}

{{- /* The namespaces config.actions.deniedNamespaces must always name, as the server's MANDATORY_DENIED_NAMESPACES,
issue #166 */ -}}
{{- define "claude-orchestrator.mandatoryDeniedNamespaces" -}}
kube-system kube-public kube-node-lease flux-system vault external-secrets kyverno
{{- end -}}

{{- /* Whether verb may be on for a kind of group and plural: "" when it may, else why not. The server's
config.valid_for is the same rule, on the kind's group and plural, never its name, issue #166. Takes a dict of verb,
group, plural */ -}}
{{- define "claude-orchestrator.validFor" -}}
{{- $flux := regexMatch "^[a-z0-9-]+\\.toolkit\\.fluxcd\\.io$" .group -}}
{{- $resource := printf "%s/%s" .group .plural -}}
{{- if eq .verb "restart" -}}
{{- if not (and (eq .group "apps") (has .plural (list "deployments" "statefulsets" "daemonsets"))) -}}
restart is only for a Deployment, StatefulSet or DaemonSet, apps/v1
{{- end -}}
{{- else if has .verb (list "delete" "delete-orphaned") -}}
{{- $undeletable := list "/secrets" "/configmaps" "/persistentvolumeclaims" "/persistentvolumes" "/namespaces" "/serviceaccounts" "/nodes" "/resourcequotas" "/limitranges" -}}
{{- $groups := list "rbac.authorization.k8s.io" "admissionregistration.k8s.io" "apiextensions.k8s.io" "apiregistration.k8s.io" "authentication.k8s.io" "authorization.k8s.io" "certificates.k8s.io" "storage.k8s.io" "policy" "kyverno.io" -}}
{{- if or (has $resource $undeletable) (has .group $groups) $flux -}}
{{ .verb }} is never for a Secret, ConfigMap, PVC, PV, Namespace, ServiceAccount, RBAC, admission, storage or policy object, or a Flux object
{{- end -}}
{{- else if has .verb (list "reconcile" "suspend" "resume") -}}
{{- if not $flux -}}
{{ .verb }} is only for a Flux object, a *.toolkit.fluxcd.io kind
{{- end -}}
{{- else if has .verb (list "force" "uninstall-without-hooks" "delete-custom-resources") -}}
{{- if not (and (eq .group "helm.toolkit.fluxcd.io") (eq .plural "helmreleases")) -}}
{{ .verb }} is only for a HelmRelease, helm.toolkit.fluxcd.io
{{- end -}}
{{- else -}}
{{ .verb }} isn't a built-in verb, only restart, delete, reconcile, force, suspend, resume, uninstall-without-hooks, delete-custom-resources and delete-orphaned
{{- end -}}
{{- end -}}

{{- /* config.actions.allowed, checked, as JSON: {"verbs": {verb: ["group/plural", ...]}, "rules": [{"group",
"plural", "verbs"}]}, the resources each verb that is on is for, and the actions RBAC's rules, issue #166. Fails on an
unknown verb or kind, or a kind a verb isn't valid for, as the server would at startup */ -}}
{{- define "claude-orchestrator.actionsPlan" -}}
{{- $actions := .Values.config.actions | default dict -}}
{{- $kinds := $actions.kinds | default dict -}}
{{- $verbs := dict -}}
{{- $rbac := dict -}}
{{- range $verb, $names := ($actions.allowed | default dict) -}}
{{- $resources := list -}}
{{- range $name := ($names | default list) -}}
{{- $kind := get $kinds $name -}}
{{- if not $kind -}}
{{- fail (printf "config.actions.allowed.%s: %s isn't in config.actions.kinds, add its api and plural there" $verb $name) -}}
{{- end -}}
{{- if not (regexMatch "^/api/v1$|^/apis/[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?/v[0-9]+((alpha|beta)[0-9]+)?$" (toString $kind.api)) -}}
{{- fail (printf "config.actions.kinds.%s.api %v isn't an API path, /api/v1 or /apis/<group>/<version>" $name $kind.api) -}}
{{- end -}}
{{- if not (regexMatch "^[a-z][a-z0-9]{0,62}$" (toString $kind.plural)) -}}
{{- fail (printf "config.actions.kinds.%s.plural %v isn't a resource's plural" $name $kind.plural) -}}
{{- end -}}
{{- $group := "" -}}
{{- if ne $kind.api "/api/v1" -}}
{{- $group = index (splitList "/" $kind.api) 2 -}}
{{- end -}}
{{- $why := include "claude-orchestrator.validFor" (dict "verb" $verb "group" $group "plural" $kind.plural) -}}
{{- if $why -}}
{{- fail (printf "config.actions.allowed.%s: %s (%s/%s) isn't valid: %s" $verb $name $group $kind.plural $why) -}}
{{- end -}}
{{- $resource := printf "%s/%s" $group $kind.plural -}}
{{- $resources = append $resources $resource -}}
{{- $rule := get $rbac $resource | default (dict "group" $group "plural" $kind.plural "verbs" (list "get")) -}}
{{- if has $verb (list "delete" "delete-orphaned") -}}
{{- $_ := set $rule "verbs" (append $rule.verbs "delete") -}}
{{- else if eq $verb "delete-custom-resources" -}}
{{- /* Only reads the HelmRelease, its state and inventory: the deletes are the wildcard rule rbac-actions.yaml adds,
issue #163 */ -}}
{{- else -}}
{{- $_ := set $rule "verbs" (append $rule.verbs "patch") -}}
{{- end -}}
{{- if has $verb (list "suspend" "resume") -}}
{{- /* The suspend reminders list what the agent suspended */ -}}
{{- $_ := set $rule "verbs" (append $rule.verbs "list") -}}
{{- end -}}
{{- $_ := set $rbac $resource $rule -}}
{{- end -}}
{{- if $resources -}}
{{- $_ := set $verbs $verb ($resources | uniq) -}}
{{- end -}}
{{- end -}}
{{- if hasKey $verbs "delete-orphaned" -}}
{{- /* delete-orphaned reads the HelmReleases and Kustomizations an object's Flux labels name, to check they are gone,
issue #242 */ -}}
{{- range $owner := (list (dict "group" "helm.toolkit.fluxcd.io" "plural" "helmreleases") (dict "group" "kustomize.toolkit.fluxcd.io" "plural" "kustomizations")) -}}
{{- $resource := printf "%s/%s" $owner.group $owner.plural -}}
{{- $rule := get $rbac $resource | default (dict "group" $owner.group "plural" $owner.plural "verbs" (list "get")) -}}
{{- $_ := set $rbac $resource $rule -}}
{{- end -}}
{{- end -}}
{{- $rules := list -}}
{{- range $resource := (keys $rbac | sortAlpha) -}}
{{- $rule := get $rbac $resource -}}
{{- $rules = append $rules (dict "group" $rule.group "plural" $rule.plural "verbs" ($rule.verbs | uniq | sortAlpha)) -}}
{{- end -}}
{{- toJson (dict "verbs" $verbs "rules" $rules) -}}
{{- end -}}

{{- /* A CEL test that variables.resource is one of the resources of the verbs given, from actionsPlan: "false" when
there are none. Takes a dict of plan, the parsed actionsPlan, and verbs, a list */ -}}
{{- define "claude-orchestrator.resourceIn" -}}
{{- $resources := list -}}
{{- range $verb := .verbs -}}
{{- range (get $.plan.verbs $verb | default list) -}}
{{- $resources = append $resources (printf "'%s'" .) -}}
{{- end -}}
{{- end -}}
{{- if $resources -}}
variables.resource in [{{ join ", " ($resources | uniq | sortAlpha) }}]
{{- else -}}
false
{{- end -}}
{{- end -}}

{{- /* The defaults of the config.actions keys added since the oldest release the chart supports, bin/ci-claude-orchestrator.sh's
OLDEST_RELEASE, as values.yaml sets them. The config helper leaves a key out of config.json while it is its default,
issue #183, and bin/ci-claude-orchestrator.sh checks these are values.yaml's and the server's defaults. A key a later
release adds to config.actions goes here too, with its default */ -}}
{{- define "claude-orchestrator.newActionDefaults" -}}
kinds:
  Deployment: {api: /apis/apps/v1, plural: deployments, aliases: [deploy]}
  StatefulSet: {api: /apis/apps/v1, plural: statefulsets, aliases: [sts]}
  DaemonSet: {api: /apis/apps/v1, plural: daemonsets, aliases: [ds]}
  ReplicaSet: {api: /apis/apps/v1, plural: replicasets, aliases: [rs]}
  Pod: {api: /api/v1, plural: pods, aliases: [po]}
  Service: {api: /api/v1, plural: services, aliases: [svc]}
  Job: {api: /apis/batch/v1, plural: jobs, aliases: []}
  Kustomization: {api: /apis/kustomize.toolkit.fluxcd.io/v1, plural: kustomizations, aliases: [ks]}
  HelmRelease: {api: /apis/helm.toolkit.fluxcd.io/v2, plural: helmreleases, aliases: [hr]}
  GitRepository: {api: /apis/source.toolkit.fluxcd.io/v1, plural: gitrepositories, aliases: [gitrepo]}
  OCIRepository: {api: /apis/source.toolkit.fluxcd.io/v1, plural: ocirepositories, aliases: [ocirepo]}
  HelmRepository: {api: /apis/source.toolkit.fluxcd.io/v1, plural: helmrepositories, aliases: [helmrepo]}
  HelmChart: {api: /apis/source.toolkit.fluxcd.io/v1, plural: helmcharts, aliases: [hc]}
  PushSecret: {api: /apis/external-secrets.io/v1alpha1, plural: pushsecrets, aliases: []}
allowed:
  restart: [Deployment, StatefulSet, DaemonSet]
  delete: [Pod, Job, ReplicaSet, Deployment, StatefulSet, DaemonSet, Service]
  reconcile: [Kustomization, HelmRelease, GitRepository, OCIRepository, HelmRepository, HelmChart]
  force: [HelmRelease]
  suspend: [Kustomization, HelmRelease]
  resume: [Kustomization, HelmRelease]
  uninstall-without-hooks: [HelmRelease]
  delete-custom-resources: [HelmRelease]
  delete-orphaned: [PushSecret, Job]
{{- end -}}
