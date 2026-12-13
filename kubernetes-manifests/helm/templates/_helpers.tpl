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

{{/*
Validate an operator-supplied ENVECTOR_AUTH_CAPABILITY_POLICY_JSON string. A
policy that is syntactically valid JSON but normalizes to EMPTY silently yields
a no-capability policy: the endpoint's ParseCapabilityPolicyJSON treats it as
"unconfigured", and authenticateGRPC then SKIPS capability enforcement — so any
correctly signed token with any role can invoke every gRPC method. Fail the
render instead of shipping that. "Normalizes to empty" covers not just `{}`, a
missing `role_capabilities` key, or empty lists, but also a list whose entries
are all UNRECOGNIZED capability names (e.g. `{"admin":["bogus"]}`): the endpoint
drops any capability that is neither a builtin (read/write/owner_bypass) nor a
dotted namespaced name (^[a-z0-9_]+(\.[a-z0-9_]+)+$, e.g. audit.read), so such a
policy passes a length check yet enforces nothing. This validator mirrors that
normalization and requires at least one capability to SURVIVE it.
Usage: {{ include "envector-chart.validateCapabilityPolicy" .Values.endpoint.auth.capabilityPolicyJson }}
Emits nothing on success; `fail`s on an effectively-empty policy.
*/}}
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
{{- /* A role list that is non-empty by count can still normalize to EMPTY at the
       endpoint: normalizeCapabilities (services/internal/auth/capability_policy.go)
       lowercases, trims, maps '-'->'_', keeps the builtins read/write/owner_bypass,
       else keeps only names matching ^[a-z0-9_]+(\.[a-z0-9_]+)+$ (dotted namespaced,
       e.g. audit.read) and DROPS everything else. So {"admin":["bogus"]} passes a
       length check yet yields a no-capability policy -> RBAC silently skipped.
       Mirror that normalization here and require at least one capability to SURVIVE,
       not merely to be present. */}}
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

{{/*
Under BUNDLED Keycloak, the bootstrap Job creates the fixed role set
(envector_reader/writer/admin) and grants the initial realm-admin user exactly
bundledKeycloak.initialAdminRole (default envector_admin). The endpoint derives
its accepted roles from ENVECTOR_AUTH_CAPABILITY_POLICY_JSON, so if an operator
supplies a custom capabilityPolicyJson that does NOT map that bootstrapped role,
the chart-created admin's tokens carry a role the policy never grants — every
call is rejected as an invalid role and the one-click bundled-auth path is
unusable. Fail the render with an actionable message instead of shipping a
guaranteed-locked-out install.

Takes a dict: {"policy": <capabilityPolicyJson string>, "role": <initialAdminRole>}.
Only meaningful when the policy is a valid JSON object with a role_capabilities
map (validateCapabilityPolicy is expected to have run first). Emits nothing on
success.
Usage:
  {{ include "envector-chart.validateBundledAdminRole" (dict "policy" $json "role" $role) }}
*/}}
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

{{/*
Under BUNDLED Keycloak with NO operator-supplied capabilityPolicyJson, the chart
injects a default policy that maps ONLY the three built-in roles
(envector_reader/writer/admin). A custom bundledKeycloak.initialAdminRole outside
that set therefore carries NO capabilities in the injected default -> the
bootstrap-created admin's token authenticates but every gRPC call is rejected as
an invalid role (the one-click admin is locked out). Fail closed at render: a
custom initialAdminRole is only allowed when the operator ALSO supplies a
capabilityPolicyJson that grants it (that path is validated separately by
validateBundledAdminRole). This collapses both the "unmapped custom role" and the
"stale custom role on downgrade" edge cases — no unmapped custom role can be set
without a policy that maps it.

Takes a dict: {"role": <initialAdminRole>}. Only invoked on the empty-policy
branch. Emits nothing when the role is one of the three built-ins.
Usage:
  {{ include "envector-chart.validateBundledDefaultRole" (dict "role" $role) }}
*/}}
{{- define "envector-chart.validateBundledDefaultRole" -}}
{{- $role := (.role | toString | trim) -}}
{{- if not (or (eq $role "envector_reader") (eq $role "envector_writer") (eq $role "envector_admin")) -}}
{{- fail (printf "bundledKeycloak.initialAdminRole=%q is a custom role, but endpoint.auth.capabilityPolicyJson is empty so the chart injects a default policy that maps ONLY envector_reader/envector_writer/envector_admin. The bootstrap Job grants the initial admin exactly %q, which the default policy never maps to any capability -> the endpoint rejects every token it issues as an invalid role and the one-click bundled-auth install is locked out. Either set bundledKeycloak.initialAdminRole to one of envector_reader/envector_writer/envector_admin, or supply an endpoint.auth.capabilityPolicyJson that grants %q a capability." $role $role $role) -}}
{{- end -}}
{{- end -}}

{{/*
Emit the SPACE-SEPARATED set of enVector realm roles the chart MANAGES under
bundled Keycloak, for the bootstrap Job's revoke reconcile. This is always the
three built-ins (envector_reader/writer/admin) PLUS every role named in an
operator-supplied capabilityPolicyJson (the only way a custom initialAdminRole is
allowed to reach the bootstrap — see validateBundledDefaultRole). The bootstrap
loop revokes any of THESE roles the managed admin still holds that is not the
currently-configured initialAdminRole, so lowering the admin from one custom role
to another actually strips the old custom privilege (not only the three
built-ins). Roles an operator granted by hand in the console are NOT listed here,
so they are never stripped.

Takes a dict: {"policy": <capabilityPolicyJson string>}.
Usage:
  {{ include "envector-chart.bundledManagedRoles" (dict "policy" $json) }}
*/}}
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

{{/*
Is the one-click sslip.io auto-derive path active?

Returns "true" when the reconcile Job (sslip-reconcile-job.yaml) should run and
own the public host, else "" (falsy). Active iff:
  - publicTls.enabled is true, AND
  - autoSslipHost resolves ON:
      * "auto" (the default) -> ON only when publicTls.host is EMPTY
        (a set host means the operator supplied a real domain -> honor it, no Job)
      * true                 -> ON regardless (still only meaningful with an empty
        host; a set host is used verbatim and the Job below early-exits)
      * false                -> OFF (force the manual two-step)
All three toggles can arrive as STRINGS via Marketplace --set, so compare on
toString throughout (a schema boolean false arrives as the string "false").
Usage: {{- if eq (include "envector-chart.publicTlsAutoSslip" .) "true" }}
*/}}
{{- define "envector-chart.publicTlsAutoSslip" -}}
{{- $enabled := eq (toString .Values.publicTls.enabled) "true" -}}
{{- $mode := .Values.publicTls.autoSslipHost | toString | trim | lower -}}
{{- $host := .Values.publicTls.host | default "" | toString | trim -}}
{{- $on := false -}}
{{- if eq $mode "false" -}}
{{- $on = false -}}
{{- else -}}
{{- /* "true" and "auto" (or any unrecognized value): derive ONLY when no host was
       set. An explicit "true" does NOT force the Job over a supplied host — a set
       host is the operator's real domain, honored verbatim; running the Job would
       overwrite the Gateway/routes/cert/issuer with a derived sslip.io name. So
       "true" and "auto" behave identically (ON iff host empty); "true" is just an
       explicit opt-in alias. Only "false" differs (manual two-step, no Job). */ -}}
{{- $on = (eq $host "") -}}
{{- end -}}
{{- if and $enabled $on -}}
true
{{- end -}}
{{- end -}}

{{/*
Effective public host to render into templates (Gateway listener hostname, both
HTTPRoute hostnames, the Certificate dnsNames, Keycloak KC_HOSTNAME, and the
endpoint OIDC issuer).

  - If publicTls.host is set, use it verbatim (production / operator domain).
  - Else, when publicTls is enabled but no host is set (BOTH the auto-derive path
    AND the manual two-step, autoSslipHost=false), use a NON-EMPTY sentinel so
    every template that gates on host-truthiness (keycloak.yaml KC_HOSTNAME,
    configmap.yaml public issuer branch) renders its PUBLIC form and the manifests
    are structurally valid — critically, so the Gateway itself renders and gets an
    LB IP to read. On the auto path the reconcile Job then overwrites this sentinel
    on the LIVE objects (Gateway/routes/cert/issuer/KC_HOSTNAME) with the real
    <ip>.sslip.io; on the manual path the operator reads the IP and re-runs with
    publicTls.host=<ip>.sslip.io. On the auto path, when a live <fullname>-public
    Gateway already has an https listener hostname ending in .sslip.io (the value the
    reconcile Job wrote), that hostname is rendered instead, so `helm upgrade` does not
    revert the live objects to the sentinel. `lookup` returns nothing under
    `helm template` and on a first install, so those render the sentinel. The lookup
    result is cluster data and is used only if it is a plain DNS name under .sslip.io.
    The sentinel is a deliberately unroutable,
    RFC 2606 style placeholder so a mis-configured install that never realigns the
    host fails closed (nothing resolves) rather than binding a plausible-looking
    wrong host.
Usage: {{ include "envector-chart.publicTlsEffectiveHost" . }}
*/}}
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

{{/*
Container-level securityContext that satisfies the Pod Security "restricted" profile.
Usage: include "envector-chart.restrictedSecurityContext" 70. The argument is the uid the image runs as.
*/}}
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

{{/*
Container-level securityContext for envector images, which run as uid/gid 1001.
Set per container, not per pod, so third-party sidecars (e.g. ubbagent) are unaffected.
*/}}
{{- define "envector-chart.nonRootSecurityContext" -}}
{{ include "envector-chart.restrictedSecurityContext" 1001 }}
{{- end -}}

{{/*
Image reference for an enVector service. A non-empty digest is appended so the
release chart resolves to the exact signed manifest, not whatever the tag
points at later. Args: image (values block), suffix (tag suffix), digest.
*/}}
{{- define "envector-chart.image" -}}
{{- $ref := printf "%s:%s%s" .image.repository (.image.tag | default "latest") (.suffix | default "") -}}
{{- if .digest }}{{ printf "%s@%s" $ref .digest }}{{ else }}{{ $ref }}{{ end -}}
{{- end -}}

{{/*
"true" when each service pod applies the schema migrations in an init container.
The Marketplace deployer passes values as strings, so "true" and "false" are
accepted too; any other value fails the render instead of disabling the step.
A scalar such as metadatadbMigrate=false fails too, since default would turn it
into an empty map and keep the step on.
*/}}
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

{{/*
Init container that runs a service image's migrate command, so the applied
migrations match the image. Args: root (.), image (values block), command,
config (the service's ConfigMap name), extraEnv (the service's extraEnv, which
can override the database settings the service then checks).
*/}}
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
