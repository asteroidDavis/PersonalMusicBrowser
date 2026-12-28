{{- define "music-browser.labels" -}}
app.kubernetes.io/part-of: music-browser
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "music-browser.tag" -}}
{{ .Values.image.tag | default .Chart.AppVersion }}
{{- end }}

{{- define "music-browser.podCommon" -}}
{{- with .root.Values.arch }}
nodeSelector:
  kubernetes.io/arch: {{ . }}
{{- end }}
securityContext:
  {{- toYaml .root.Values.podSecurityContext | nindent 2 }}
  {{- with .fsGroup }}
  fsGroup: {{ . }}
  {{- end }}
{{- end }}

{{- define "music-browser.podAnnotations" -}}
{{- if .Values.mesh.sidecars }}
sidecar.istio.io/proxyCPU: {{ .Values.mesh.proxyResources.requests.cpu | quote }}
sidecar.istio.io/proxyMemory: {{ .Values.mesh.proxyResources.requests.memory | quote }}
sidecar.istio.io/proxyMemoryLimit: {{ .Values.mesh.proxyResources.limits.memory | quote }}
{{- end }}
{{- end }}

{{- define "music-browser.dataVolume" -}}
- name: data
  {{- if .p.hostPath }}
  hostPath:
    path: {{ .p.hostPath }}
    type: DirectoryOrCreate
  {{- else }}
  persistentVolumeClaim:
    claimName: {{ .name }}-data
  {{- end }}
{{- end }}

{{- define "music-browser.pvc" -}}
{{- if not .p.hostPath }}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: {{ .name }}-data
  annotations:
    helm.sh/resource-policy: keep
spec:
  accessModes: [ReadWriteOnce]
  {{- with .p.storageClass }}
  storageClassName: {{ . }}
  {{- end }}
  resources:
    requests:
      storage: {{ .p.size }}
{{- end }}
{{- end }}
