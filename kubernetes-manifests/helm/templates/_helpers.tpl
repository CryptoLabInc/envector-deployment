{{/* envector-chart/templates/_helpers.tpl */}}

{{/*
Expand the name of the chart.
*/}}
{{- define "envector-chart.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "envector-chart.fullname" -}}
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
{{- define "envector-chart.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "envector-chart.labels" -}}
helm.sh/chart: {{ include "envector-chart.chart" . }}
{{ include "envector-chart.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "envector-chart.selectorLabels" -}}
app.kubernetes.io/name: {{ include "envector-chart.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "envector-chart.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
    {{ default (include "envector-chart.fullname" .) .Values.serviceAccount.name }}
{{- else -}}
    {{ default "default" .Values.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/*
Component names — short defaults to keep total resource names under 63 chars.
fullname (up to 40 chars) + "-" + component (up to 12 chars) + suffix room.
Override via .Values.<component>.name if needed.
*/}}
{{- define "envector-chart.endpointName" -}}
{{- default "endpoint" .Values.endpoint.name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "envector-chart.backendName" -}}
{{- default "backend" .Values.backend.name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "envector-chart.computeName" -}}
{{- default "compute" .Values.compute.name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "envector-chart.orchestratorName" -}}
{{- default "orch" .Values.orchestrator.name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "envector-chart.shaperName" -}}
{{- default "shaper" .Values.shaper.name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "envector-chart.auditName" -}}
{{- default "audit" .Values.audit.name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "envector-chart.auditLogmqName" -}}
{{- default "audit-logmq" .Values.audit.logmq.name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Get DB secret name based on externalSecret/existingSecret/default
Priority: externalSecret.name > existingSecrets.dbSecret > default
*/}}
{{- define "envector-chart.dbSecretName" -}}
{{- if .Values.externalSecrets.dbSecret.enabled }}
{{- $defaultSecretName := printf "%s-db-eso" (include "envector-chart.fullname" .) }}
{{- default $defaultSecretName .Values.externalSecrets.dbSecret.name }}
{{- else if ne (.Values.existingSecrets.dbSecret | default "") "" }}
{{- .Values.existingSecrets.dbSecret }}
{{- else }}
{{- printf "%s-db-secret" (include "envector-chart.fullname" .) }}
{{- end }}
{{- end -}}

{{/*
Get Storage secret name based on externalSecret/existingSecret/default
Priority: externalSecret.name > existingSecrets.storageSecret > default
*/}}
{{- define "envector-chart.storageSecretName" -}}
{{- if .Values.externalSecrets.storageSecret.enabled }}
{{- $defaultSecretName := printf "%s-storage-eso" (include "envector-chart.fullname" .) }}
{{- default $defaultSecretName .Values.externalSecrets.storageSecret.name }}
{{- else if ne (.Values.existingSecrets.storageSecret | default "") "" }}
{{- .Values.existingSecrets.storageSecret }}
{{- else }}
{{- printf "%s-storage-secret" (include "envector-chart.fullname" .) }}
{{- end }}
{{- end -}}

{{/*
Construct Cloud SQL DB URL via auth proxy.
IAM user derived from SA name + project (from instanceConnectionName).
*/}}
{{- define "envector-chart.cloudSQLDbURL" -}}
{{- $proxyHost := printf "%s-cloud-sql-proxy" (include "envector-chart.fullname" .) -}}
{{- $parts := splitList ":" .Values.cloudSQL.instanceConnectionName -}}
{{- $project := index $parts 0 -}}
{{- $saName := include "envector-chart.serviceAccountName" . -}}
{{- printf "host=%s port=5432 dbname=%s user=%s@%s.iam sslmode=disable" $proxyHost .Values.cloudSQL.database $saName $project -}}
{{- end -}}

{{/*
Compute storage endpoint from host/port.
Only returns "<host>:<port>" when both are provided; otherwise returns "".
*/}}
{{- define "envector-chart.storageEndpoint" -}}
{{- $host := .Values.externalServices.storage.host | default "" -}}
{{- $port := .Values.externalServices.storage.port | default "" | toString -}}
{{- if and $host $port -}}
{{- printf "%s:%s" $host $port -}}
{{- else -}}
{{- "" -}}
{{- end -}}
{{- end -}}

{{/*
GOMAXPROCS pinned to the container CPU limit via the downward API. Keeps the
Go runtime from spawning node-core-count threads and getting CFS-throttled into
missing liveness/readiness probes. Falls back to node CPUs when no cpu limit is
set. Render inside a container's `env:` list.
*/}}
{{- define "envector-chart.gomaxprocsEnv" -}}
- name: GOMAXPROCS
  valueFrom:
    resourceFieldRef:
      resource: limits.cpu
      divisor: "1"
{{- end -}}

{{- define "envector-chart.validateCapabilityPolicy" -}}
{{- $raw := . | toString | trim -}}
{{- if $raw -}}
{{- $parsed := dict -}}
{{- if not (mustRegexMatch "^\\s*\\{" $raw) -}}
{{- fail (printf "endpoint.auth.capabilityPolicyJson must be a JSON object mapping roles to capabilities, e.g. {\"role_capabilities\":{\"envector_admin\":[\"read\",\"write\",\"owner_bypass\"]}}. Got: %s" $raw) -}}
{{- end -}}
{{- $parsed = mustFromJson $raw -}}
{{- $rc := index $parsed "role_capabilities" -}}
{{- if not $rc -}}
{{- fail (printf "endpoint.auth.capabilityPolicyJson has no \"role_capabilities\" mapping, so it normalizes to a no-capability policy and the endpoint would SKIP RBAC enforcement (any signed token could call every method). Provide at least one role->capabilities entry, e.g. {\"role_capabilities\":{\"envector_admin\":[\"read\",\"write\",\"owner_bypass\"]}}. Got: %s" $raw) -}}
{{- end -}}
{{- $nonEmpty := false -}}
{{- range $role, $caps := $rc -}}
{{- if and (trim (toString $role)) $caps -}}
{{- range $cap := $caps -}}
{{- $norm := $cap | toString | trim | lower | replace "-" "_" -}}
{{- if or (eq $norm "read") (eq $norm "write") (eq $norm "owner_bypass") (mustRegexMatch "^[a-z0-9_]+(\\.[a-z0-9_]+)+$" $norm) -}}
{{- $nonEmpty = true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not $nonEmpty -}}
{{- fail (printf "endpoint.auth.capabilityPolicyJson grants no RECOGNIZED capability (every listed capability is dropped by the endpoint's normalization — accepted values are the builtins read/write/owner_bypass or a dotted namespaced name matching ^[a-z0-9_]+(\\.[a-z0-9_]+)+$ such as audit.read). It therefore normalizes to a no-capability policy and the endpoint would SKIP RBAC enforcement (any signed token could call every method). Provide at least one role->capabilities entry using an accepted capability name. Got: %s" $raw) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "envector-chart.validateBundledAdminRole" -}}
{{- $raw := (.policy | toString | trim) -}}
{{- $role := (.role | toString | trim) -}}
{{- if and $raw $role -}}
{{- $parsed := mustFromJson $raw -}}
{{- $rc := index $parsed "role_capabilities" -}}
{{- $granted := false -}}
{{- if $rc -}}
{{- range $r, $caps := $rc -}}
{{- if eq ($r | toString | trim) $role -}}
{{- if $caps -}}
{{- range $cap := $caps -}}
{{- $norm := $cap | toString | trim | lower | replace "-" "_" -}}
{{- if or (eq $norm "read") (eq $norm "write") (eq $norm "owner_bypass") (mustRegexMatch "^[a-z0-9_]+(\\.[a-z0-9_]+)+$" $norm) -}}
{{- $granted = true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not $granted -}}
{{- fail (printf "bundledKeycloak.enabled=true but the supplied endpoint.auth.capabilityPolicyJson does not grant any capability to the bootstrapped admin role %q (bundledKeycloak.initialAdminRole). The bootstrap Job creates the realm admin with exactly that role, so the endpoint would reject every token it issues as an invalid role and the one-click bundled-auth install would be unusable. Add a %q -> [read,write,owner_bypass] (or your desired capabilities) entry to the policy, or set bundledKeycloak.initialAdminRole to a role the policy already grants. Policy: %s" $role $role $raw) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "envector-chart.validateBundledDefaultRole" -}}
{{- $role := (.role | toString | trim) -}}
{{- if not (or (eq $role "envector_reader") (eq $role "envector_writer") (eq $role "envector_admin")) -}}
{{- fail (printf "bundledKeycloak.initialAdminRole=%q is a custom role, but endpoint.auth.capabilityPolicyJson is empty so the chart injects a default policy that maps ONLY envector_reader/envector_writer/envector_admin. The bootstrap Job grants the initial admin exactly %q, which the default policy never maps to any capability -> the endpoint rejects every token it issues as an invalid role and the one-click bundled-auth install is locked out. Either set bundledKeycloak.initialAdminRole to one of envector_reader/envector_writer/envector_admin, or supply an endpoint.auth.capabilityPolicyJson that grants %q a capability." $role $role $role) -}}
{{- end -}}
{{- end -}}

{{- define "envector-chart.bundledManagedRoles" -}}
{{- $roles := list "envector_reader" "envector_writer" "envector_admin" -}}
{{- $raw := (.policy | toString | trim) -}}
{{- if $raw -}}
{{- if (mustRegexMatch "^\\s*\\{" $raw) -}}
{{- $parsed := mustFromJson $raw -}}
{{- $rc := index $parsed "role_capabilities" -}}
{{- if $rc -}}
{{- range $r, $caps := $rc -}}
{{- $rn := ($r | toString | trim) -}}
{{- if and $rn (not (has $rn $roles)) -}}
{{- $roles = append $roles $rn -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- join " " $roles -}}
{{- end -}}

{{- define "envector-chart.publicTlsAutoSslip" -}}
{{- $enabled := eq (toString .Values.publicTls.enabled) "true" -}}
{{- $mode := .Values.publicTls.autoSslipHost | toString | trim | lower -}}
{{- $host := .Values.publicTls.host | default "" | toString | trim -}}
{{- $on := false -}}
{{- if eq $mode "false" -}}
{{- $on = false -}}
{{- else -}}
{{- $on = (eq $host "") -}}
{{- end -}}
{{- if and $enabled $on -}}
true
{{- end -}}
{{- end -}}

{{- define "envector-chart.publicTlsEffectiveHost" -}}
{{- $host := .Values.publicTls.host | default "" | toString | trim -}}
{{- if $host -}}
{{- $host -}}
{{- else if eq (toString .Values.publicTls.enabled) "true" -}}
{{- $live := "" -}}
{{- if eq (include "envector-chart.publicTlsAutoSslip" .) "true" -}}
{{- $gw := lookup "gateway.networking.k8s.io/v1" "Gateway" .Release.Namespace (printf "%s-public" (include "envector-chart.fullname" .)) -}}
{{- range (dig "spec" "listeners" (list) $gw) -}}
{{- if eq (dig "name" "" .) "https" -}}
{{- $live = dig "hostname" "" . | toString -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)*[.]sslip[.]io$" $live -}}
{{- $live -}}
{{- else -}}
{{- "pending.sslip.invalid" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "envector-chart.restrictedSecurityContext" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: {{ . }}
  runAsGroup: {{ . }}
  allowPrivilegeEscalation: false
  capabilities:
    drop: ["ALL"]
  seccompProfile:
    type: RuntimeDefault
{{- end -}}

{{- define "envector-chart.nonRootSecurityContext" -}}
{{ include "envector-chart.restrictedSecurityContext" 1001 }}
{{- end -}}

{{- define "envector-chart.image" -}}
{{- $ref := printf "%s:%s%s" .image.repository (.image.tag | default "latest") (.suffix | default "") -}}
{{- if .digest }}{{ printf "%s@%s" $ref .digest }}{{ else }}{{ $ref }}{{ end -}}
{{- end -}}

{{- define "envector-chart.metadatadbMigrate" -}}
{{- $config := .Values.metadatadbMigrate -}}
{{- if kindIs "invalid" $config }}{{ $config = dict }}{{ end -}}
{{- if not (kindIs "map" $config) -}}
{{- fail "metadatadbMigrate must be a map such as {enabled: false}" -}}
{{- end -}}
{{- $value := toString (dig "enabled" true $config) -}}
{{- if not (has $value (list "true" "false")) -}}
{{- fail "metadatadbMigrate.enabled must be true or false" -}}
{{- end -}}
{{- if eq $value "true" }}true{{ end -}}
{{- end -}}

{{- define "envector-chart.metadatadbMigrateContainer" -}}
- name: metadatadb-migrate
  image: "{{ include "envector-chart.image" (dict "image" .image "digest" .image.digest) }}"
  imagePullPolicy: {{ .image.pullPolicy | default "IfNotPresent" }}
  {{- include "envector-chart.nonRootSecurityContext" .root | nindent 2 }}
  command: {{ toJson .command }}
  envFrom:
    - configMapRef:
        name: {{ .config }}
    - secretRef:
        name: {{ include "envector-chart.dbSecretName" .root }}
    {{- if .root.Values.observability.enabled }}
    - configMapRef:
        name: {{ include "envector-chart.fullname" .root }}-otel-config
    {{- end }}
  env:
    - name: OTEL_SERVICE_NAME
      value: metadatadb-migrate
    {{- with .extraEnv }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
{{- end -}}
