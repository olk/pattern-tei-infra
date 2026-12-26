{{/*
Common labels. Call with (dict "root" $ "name" <workload name> "component" "embed"|"rerank").
*/}}
{{- define "pattern-tei-infra.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version | replace "+" "_" | quote }}
app.kubernetes.io/name: {{ .name | quote }}
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
app.kubernetes.io/version: {{ .root.Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .root.Release.Service | quote }}
app.kubernetes.io/component: {{ .component | quote }}
{{- end }}

{{/*
Selector labels; keep stable across upgrades. Same arguments as labels.
*/}}
{{- define "pattern-tei-infra.selectorLabels" -}}
app.kubernetes.io/name: {{ .name | quote }}
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
app.kubernetes.io/component: {{ .component | quote }}
{{- end }}

{{/* Render-time guard: namespace must be ai and each lane must be gpu or cpu. */}}
{{- define "pattern-tei-infra.validate" -}}
{{- if ne .Release.Namespace .Values.namespace -}}
{{- fail (printf "the chart must be installed into namespace %q (got %q): use `helm ... --namespace %s`" .Values.namespace .Release.Namespace .Values.namespace) -}}
{{- end -}}
{{- $lanes := list "gpu" "cpu" -}}
{{- if not (has .Values.lane $lanes) -}}
{{- fail (printf "lane must be \"gpu\" or \"cpu\" (got %q)" .Values.lane) -}}
{{- end -}}
{{- range $component := list "embed" "rerank" -}}
{{- $workload := index $.Values $component -}}
{{- $lane := default $.Values.lane $workload.lane -}}
{{- if not (has $lane $lanes) -}}
{{- fail (printf "%s.lane must be \"gpu\" or \"cpu\" (got %q)" $component $lane) -}}
{{- end -}}
{{- if and (eq $lane "gpu") (lt (int $workload.gpuCount) 1) -}}
{{- fail (printf "%s.gpuCount must be >= 1 when lane is gpu" $component) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Docker Hub repository for the effective workload lane.
Args: dict "component" "embed"|"rerank" "workload" .Values.embed "lane" "gpu"|"cpu"
*/}}
{{- define "pattern-tei-infra.laneImage" -}}
{{- $key := printf "%sRepository" .lane -}}
{{- required (printf "%s.image.%s is required" .component $key) (index .workload.image $key) -}}
{{- end }}

{{/*
Resources for the workload's lane: gpu adds nvidia.com/gpu: <gpuCount> to
limits, cpu removes any nvidia.com/gpu entry. Args: dict "resources" <map>
"lane" "gpu"|"cpu" "gpuCount" <int>.
*/}}
{{- define "pattern-tei-infra.resources" -}}
{{- $resources := deepCopy (.resources | default (dict)) -}}
{{- $limits := default (dict) $resources.limits -}}
{{- if eq .lane "gpu" -}}
{{- $_ := set $limits "nvidia.com/gpu" (int .gpuCount) -}}
{{- else -}}
{{- $_ := unset $limits "nvidia.com/gpu" -}}
{{- end -}}
{{- if $limits -}}
{{- $_ := set $resources "limits" $limits -}}
{{- else -}}
{{- $_ := unset $resources "limits" -}}
{{- end -}}
{{- toYaml $resources -}}
{{- end }}
