{{- define "kubesleep.fullname" -}}
{{- if contains .Chart.Name .Release.Name }}{{ .Release.Name | trunc 52 | trimSuffix "-" }}{{ else }}{{ printf "%s-%s" .Release.Name .Chart.Name | trunc 52 | trimSuffix "-" }}{{ end }}
{{- end }}

{{- define "kubesleep.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end }}

{{- define "kubesleep.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}{{ default (include "kubesleep.fullname" .) .Values.serviceAccount.name }}{{ else }}{{ default "default" .Values.serviceAccount.name }}{{ end }}
{{- end }}

{{- define "kubesleep.claimName" -}}
{{- default (include "kubesleep.fullname" .) .Values.persistence.existingClaim }}
{{- end }}

{{/* Validate values once. */}}
{{- define "kubesleep.validate" -}}
{{- if and (not .Values.all) (empty .Values.namespaces) }}{{ fail "set namespaces: [...] or all: true" }}{{ end }}
{{- if and .Values.all (not (empty .Values.namespaces)) }}{{ fail "set either namespaces or all, not both" }}{{ end }}
{{- range concat .Values.namespaces .Values.exclude }}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" .) }}{{ fail (printf "not a namespace name: %q" .) }}{{ end }}
{{- end }}
{{- if has .Release.Namespace .Values.namespaces }}{{ fail "namespaces must not contain the namespace kubesleep runs in" }}{{ end }}
{{- end }}
