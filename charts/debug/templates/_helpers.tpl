{{- define "debug-pod.name" -}}
debug-pod
{{- end }}

{{- /* The image, with the registry prefix (CORP_REGISTRY, or CORP_MIRROR for a mirrored Docker Hub image) if set */ -}}
{{- define "debug-pod.image" -}}
{{- if .Values.registry -}}
{{- printf "%s/%s:%s" (trimSuffix "/" .Values.registry) .Values.image.repository .Values.image.tag -}}
{{- else -}}
{{- printf "%s:%s" .Values.image.repository .Values.image.tag -}}
{{- end -}}
{{- end }}

{{- define "debug-pod.securityContext" -}}
{{- if eq .Values.secContext "ROOT" }}
securityContext:
  privileged: true
  allowPrivilegeEscalation: true
  readOnlyRootFilesystem: false
  runAsUser: 0
  runAsGroup: 0
{{- else }}
securityContext:
  allowPrivilegeEscalation: false
  capabilities:
    drop:
      - ALL
  readOnlyRootFilesystem: true
  runAsNonRoot: true
  seccompProfile:
    type: RuntimeDefault
{{- end }}
{{- end }}