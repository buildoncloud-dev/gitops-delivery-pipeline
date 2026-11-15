{{- define "delivery-app.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "delivery-app.fullname" -}}
{{- include "delivery-app.name" . -}}
{{- end -}}

{{- define "delivery-app.labels" -}}
app.kubernetes.io/name: {{ include "delivery-app.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: gitops-delivery
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "delivery-app.selectorLabels" -}}
app.kubernetes.io/name: {{ include "delivery-app.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
