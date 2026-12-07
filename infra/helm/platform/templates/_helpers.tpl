{{- define "aevico.labels" -}}
app.kubernetes.io/part-of: aevico-platform
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
