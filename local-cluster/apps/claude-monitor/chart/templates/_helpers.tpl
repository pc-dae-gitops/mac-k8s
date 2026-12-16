{{- define "claude-monitor.name" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "claude-monitor.serviceAccountName" -}}
{{- default (include "claude-monitor.name" .) .Values.serviceAccount.name -}}
{{- end -}}

{{- define "claude-monitor.labels" -}}
app.kubernetes.io/name: claude-monitor
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "claude-monitor.selectorLabels" -}}
app.kubernetes.io/name: claude-monitor
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "claude-monitor.imagePullSecretName" -}}
{{- default (dig "corp" "imagePullSecretName" "" .Values.global) .Values.imagePullSecretName -}}
{{- end -}}

{{- /*
The image: imageOverride if set, otherwise the registry prefix, the CORP_REGISTRY, else the CORP_MIRROR, else none
(Docker Hub), then image.repository:image.tag
*/ -}}
{{- define "claude-monitor.image" -}}
{{- if .Values.imageOverride -}}
{{- .Values.imageOverride -}}
{{- else -}}
{{- $mirror := trimSuffix "/" (dig "corp" "mirrorRegistry" "" .Values.global) -}}
{{- $registry := trimSuffix "/" (dig "corp" "registry" "" .Values.global) -}}
{{- $prefix := default $mirror $registry -}}
{{- if $prefix -}}
{{- printf "%s/%s:%s" $prefix .Values.image.repository .Values.image.tag -}}
{{- else -}}
{{- printf "%s:%s" .Values.image.repository .Values.image.tag -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The monitor's configuration, config with clusterName, configRepo, the listen address and the key file */ -}}
{{- define "claude-monitor.config" -}}
{{- $cfg := deepCopy (default dict .Values.config) -}}
{{- $_ := set $cfg "clusterName" (required "clusterName is required" .Values.clusterName) -}}
{{- $_ := set $cfg "configRepo" (required "configRepo, owner/repo, is required" .Values.configRepo) -}}
{{- $_ := set $cfg "listen" ":8080" -}}
{{- $gh := deepCopy (default dict (get $cfg "github")) -}}
{{- $_ := set $gh "privateKeyFile" "/etc/claude-monitor/github/private-key" -}}
{{- $_ := set $cfg "github" $gh -}}
{{- toYaml $cfg -}}
{{- end -}}
