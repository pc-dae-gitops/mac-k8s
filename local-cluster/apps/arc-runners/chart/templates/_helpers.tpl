{{- define "arc-runners.namespace" -}}
{{- default .Release.Namespace .Values.namespace -}}
{{- end -}}

{{- define "arc-runners.chartSourceName" -}}
{{- printf "%s-runnerset-chart" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "arc-runners.imagePullSecretName" -}}
{{- default (dig "corp" "imagePullSecretName" "" .Values.global) .Values.imagePullSecretName -}}
{{- end -}}

{{- /* The mirror for public images, CORP_MIRROR, same image paths as upstream. Empty if there is none */ -}}
{{- define "arc-runners.mirror" -}}
{{- trimSuffix "/" (dig "corp" "mirrorRegistry" "" .Values.global) -}}
{{- end -}}

{{- /* The organisation's own registry, CORP_REGISTRY. Empty if there is none */ -}}
{{- define "arc-runners.registry" -}}
{{- trimSuffix "/" (dig "corp" "registry" "" .Values.global) -}}
{{- end -}}

{{- /*
The runner image: runnerImage if set, otherwise the registry prefix, the CORP_REGISTRY, else the CORP_MIRROR, else none
(Docker Hub), then runnerImageRepository:runnerImageTag
*/ -}}
{{- define "arc-runners.runnerImage" -}}
{{- if .Values.runnerImage -}}
{{- .Values.runnerImage -}}
{{- else -}}
{{- $prefix := default (include "arc-runners.mirror" .) (include "arc-runners.registry" .) -}}
{{- if $prefix -}}
{{- printf "%s/%s:%s" $prefix .Values.runnerImageRepository .Values.runnerImageTag -}}
{{- else -}}
{{- printf "%s:%s" .Values.runnerImageRepository .Values.runnerImageTag -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The upstream chart's OCI registry, the mirror's if there is one and upstream.registry is not set */ -}}
{{- define "arc-runners.upstreamRegistry" -}}
{{- if .Values.upstream.registry -}}
{{- .Values.upstream.registry -}}
{{- else -}}
{{- printf "oci://%s/actions/actions-runner-controller-charts" (default "ghcr.io" (include "arc-runners.mirror" .)) -}}
{{- end -}}
{{- end -}}

{{- /* Secret for the OCIRepository, the pull secret when the chart comes from a corporate registry */ -}}
{{- define "arc-runners.upstreamSecretRef" -}}
{{- if .Values.upstream.secretRef -}}
{{- .Values.upstream.secretRef -}}
{{- else if include "arc-runners.mirror" . -}}
{{- include "arc-runners.imagePullSecretName" . -}}
{{- end -}}
{{- end -}}

{{- /*
The runner pods' PriorityClass, see runner.priorityClass in values.yaml: the chart's own, cluster scoped, so named after
the namespace and release, unique per runner scale set, when create is on, else name, else none
*/ -}}
{{- define "arc-runners.priorityClassName" -}}
{{- with .Values.runner.priorityClass -}}
{{- if .create -}}
{{- printf "arc-runner-%s-%s" (include "arc-runners.namespace" $) $.Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- .name -}}
{{- end -}}
{{- end -}}
{{- end -}}
