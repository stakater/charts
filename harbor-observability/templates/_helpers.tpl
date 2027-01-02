{{/*
Expand the name of the chart.
*/}}
{{- define "harbor-observability.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "harbor-observability.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "harbor-observability.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "harbor-observability.labels" -}}
helm.sh/chart: {{ include "harbor-observability.chart" . }}
{{ include "harbor-observability.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "harbor-observability.selectorLabels" -}}
app.kubernetes.io/name: {{ include "harbor-observability.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Namespace the monitoring objects are created in. Must be the namespace Harbor
runs in, so user-workload monitoring can resolve the scrape targets.
*/}}
{{- define "harbor-observability.namespace" -}}
{{- .Values.global.namespace | default .Release.Namespace }}
{{- end }}

{{/*
A part's selector labels, as the hardened Harbor chart labels its pods and
services: (list . "core"). Verified against that chart's _helpers.tpl —
app.kubernetes.io/name is the CHART name (harbor), instance the release.
*/}}
{{- define "harbor-observability.harborPartSelector" -}}
app.kubernetes.io/name: {{ (index . 0).Values.harbor.name }}
app.kubernetes.io/instance: {{ (index . 0).Values.harbor.release }}
app.kubernetes.io/component: {{ index . 1 }}
{{- end }}
