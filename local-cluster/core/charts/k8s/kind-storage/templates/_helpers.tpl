{{/*
The pod of the Job and the CronJob
Usage: include "kind-storage.pod" (dict "root" . "image" <image>)
*/}}
{{- define "kind-storage.pod" }}
serviceAccountName: kind-storage
restartPolicy: Never
imagePullSecrets: {{- include "addon.imagePullSecrets" .root | nindent 2 }}
securityContext:
  runAsNonRoot: true
  runAsUser: 65534
  runAsGroup: 65534
  seccompProfile:
    type: RuntimeDefault
containers:
  - name: kind-storage
    image: {{ .image }}
    command: [bash, /kind-storage/kind-storage.sh, /kind-storage/storageclasses.yaml]
    env:
      # kubectl's discovery cache
      - name: HOME
        value: /tmp
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: [ALL]
    {{- with .root.Values.resources }}
    resources: {{- toYaml . | nindent 6 }}
    {{- end }}
    volumeMounts:
      - name: kind-storage
        mountPath: /kind-storage
        readOnly: true
      - name: tmp
        mountPath: /tmp
volumes:
  - name: kind-storage
    configMap:
      name: kind-storage
  - name: tmp
    emptyDir: {}
{{- end }}
