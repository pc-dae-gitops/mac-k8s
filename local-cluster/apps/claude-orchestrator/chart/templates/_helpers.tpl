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
{{- $_ := set $config "dataDir" "/data" -}}
{{- $_ := set $config "listenPort" (int .Values.service.port) -}}
{{- toPrettyJson $config -}}
{{- end -}}
