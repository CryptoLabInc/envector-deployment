#!/usr/bin/env bash
# keycloak_stack.sh -- start, reuse or remove a development Keycloak in its own Kubernetes namespace, the token issuer
# for the KMS and the products that use it. See docs/design/kms-compose-he-kms-stack-v1.md.
#
#   keycloak_stack.sh up    --namespace NS [--no-import]
#   keycloak_stack.sh down  --namespace NS     delete the namespace
#
# up labels the namespace cryptolab.io/role=keycloak (the KMS and envector network rules reach it by that label),
# applies keycloak.yaml with the realms of deployment/docker-compose/keycloak/import (none with --no-import: with KMS
# the seed makes the KMS's realm he-kms and adds envector's part), waits until Keycloak answers,
# and prints KEY=VALUE lines on stdout:
#   KEYCLOAK_ISSUER_BASE   the URL clients use and tokens carry as issuer (KEYCLOAK_HOSTNAME, default
#                          http://localhost:<NodePort>); an issuer is $KEYCLOAK_ISSUER_BASE/realms/<realm>
#   KEYCLOAK_BACKCHANNEL   the same Keycloak as pods reach it, for JWKS URLs (http://keycloak.NS.svc.cluster.local:8080)
# KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME and KEYCLOAK_BOOTSTRAP_ADMIN_PASSWORD (default kcadmin/kcadmin, as in compose) name
# the admin Keycloak creates on its first start. Keycloak listens on a NodePort, so anyone who reaches a node can sign
# in to the admin console with them and issue tokens for the KMS and the products that use it.
set -euo pipefail

DEV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${DEV_DIR}/../../.." && pwd)"

die() { printf '[keycloak-stack] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $# -ge 1 ]] || die "a command is required: up or down (see --help)"
case "$1" in
  -h|--help) sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  up|down) COMMAND="$1"; shift ;;
  *) die "unknown command: $1 (up or down)" ;;
esac
NS=""
NO_IMPORT=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace) NS="${2:?--namespace requires a value}"; shift 2 ;;
    --no-import) NO_IMPORT=true; shift ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[[ -n "${NS}" ]] || die "--namespace is required"
k() { kubectl -n "${NS}" "$@"; }

if [[ "${COMMAND}" == down ]]; then
  kubectl delete namespace "${NS}" --ignore-not-found --wait=true >&2
  exit 0
fi

kubectl create namespace "${NS}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl label namespace "${NS}" cryptolab.io/role=keycloak --overwrite >/dev/null
realm_files=(--from-file="${ROOT_DIR}/deployment/docker-compose/keycloak/import")
! "${NO_IMPORT}" || realm_files=()
k create configmap keycloak-realms ${realm_files[@]+"${realm_files[@]}"} \
  --dry-run=client -o yaml | k apply -f - >/dev/null
# Keycloak reads the admin on its first start only, so a rerun keeps the Secret that start used.
admin="$(k get secret keycloak-admin --ignore-not-found -o name)"
[[ -n "${admin}" ]] || k create secret generic keycloak-admin \
  --from-literal=username="${KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME:-kcadmin}" \
  --from-literal=password="${KEYCLOAK_BOOTSTRAP_ADMIN_PASSWORD:-kcadmin}" >/dev/null
roles="$(k get secret keycloak-roles-client --ignore-not-found -o name)"
[[ -n "${roles}" ]] || k create secret generic keycloak-roles-client \
  --from-literal=secret="${HE_KMS_ROLES_CLIENT_SECRET:-$(head -c 24 /dev/urandom | base64 | tr -d '/+=')}" >/dev/null
k apply -f "${DEV_DIR}/keycloak.yaml" >/dev/null
# The issuer names the NodePort, which exists only once the Service does; the pod waits for this ConfigMap.
node_port="$(k get service keycloak -o jsonpath='{.spec.ports[0].nodePort}')"
issuer_base="${KEYCLOAK_HOSTNAME:-http://localhost:${node_port}}"
previous="$(k get configmap keycloak-hostname --ignore-not-found -o jsonpath='{.data.KC_HOSTNAME}')"
k create configmap keycloak-hostname --from-literal=KC_HOSTNAME="${issuer_base}" \
  --dry-run=client -o yaml | k apply -f - >/dev/null
# A running pod keeps the environment it started with.
[[ -z "${previous}" || "${previous}" == "${issuer_base}" ]] || k rollout restart deployment/keycloak >/dev/null
k rollout status deployment/keycloak --timeout=600s >/dev/null \
  || die "Keycloak did not become ready; see: kubectl -n ${NS} logs deployment/keycloak"
printf 'KEYCLOAK_ISSUER_BASE=%s\nKEYCLOAK_BACKCHANNEL=http://keycloak.%s.svc.cluster.local:8080\n' "${issuer_base%/}" "${NS}"
