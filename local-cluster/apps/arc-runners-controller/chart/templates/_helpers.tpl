{{- define "arc-runners-controller.chartSourceName" -}}
{{- printf "%s-controller-chart" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- /* The mirror for public images, CORP_MIRROR, same image paths as upstream. Empty if there is none */ -}}
{{- define "arc-runners-controller.mirror" -}}
{{- trimSuffix "/" (dig "corp" "mirrorRegistry" "" .Values.global) -}}
{{- end -}}

{{- define "arc-runners-controller.imagePullSecretName" -}}
{{- default (dig "corp" "imagePullSecretName" "" .Values.global) .Values.imagePullSecretName -}}
{{- end -}}

{{- /* The upstream chart's OCI registry, the mirror's if there is one and upstream.registry is not set */ -}}
{{- define "arc-runners-controller.upstreamRegistry" -}}
{{- if .Values.upstream.registry -}}
{{- .Values.upstream.registry -}}
{{- else -}}
{{- printf "oci://%s/actions/actions-runner-controller-charts" (default "ghcr.io" (include "arc-runners-controller.mirror" .)) -}}
{{- end -}}
{{- end -}}

{{- /* Secret for the OCIRepository, the pull secret when the chart comes from a corporate registry */ -}}
{{- define "arc-runners-controller.upstreamSecretRef" -}}
{{- if .Values.upstream.secretRef -}}
{{- .Values.upstream.secretRef -}}
{{- else if include "arc-runners-controller.mirror" . -}}
{{- include "arc-runners-controller.imagePullSecretName" . -}}
{{- end -}}
{{- end -}}

{{- /* The controller image, also used for the listener pods, the mirror's if there is one and image.repository is not set */ -}}
{{- define "arc-runners-controller.imageRepository" -}}
{{- if .Values.image.repository -}}
{{- .Values.image.repository -}}
{{- else -}}
{{- printf "%s/actions/gha-runner-scale-set-controller" (default "ghcr.io" (include "arc-runners-controller.mirror" .)) -}}
{{- end -}}
{{- end -}}
