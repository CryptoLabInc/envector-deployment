#!/usr/bin/env bash
# keycloak_stack.sh -- start, reuse or stop a development Keycloak as its own compose project, the token issuer for
# the KMS and the products that use it. See docs/design/kms-compose-he-kms-stack-v1.md.
#
#   keycloak_stack.sh up            --project NAME [--env-file FILE] [--no-import]
#   keycloak_stack.sh down          --project NAME [--env-file FILE]     stop; the realm database stays
#   keycloak_stack.sh down-volumes  --project NAME [--env-file FILE]     also remove the realm database
#
# up starts docker-compose.keycloak.yml (or reuses it), waits until it answers, and prints KEY=VALUE lines on stdout:
#   KEYCLOAK_ISSUER_BASE   the URL clients use and tokens carry as issuer (KEYCLOAK_HOSTNAME, default
#                          http://localhost:$KEYCLOAK_HOST_PORT); an issuer is $KEYCLOAK_ISSUER_BASE/realms/<realm>
#   KEYCLOAK_BACKCHANNEL   the same Keycloak as containers of other compose projects reach it, for JWKS URLs
#                          (http://host.docker.internal:<port>; those containers need extra_hosts host-gateway)
#
# up imports envector's realm (keycloak/import/envector-realm.json) on the first start; --no-import, for a stack with
# KMS, imports nothing: the seed makes the KMS's realm he-kms and adds envector's part to it.
#
# KEYCLOAK_HOST_PORT (default 8082) must be a fixed port number: the issuer is fixed before Keycloak starts. Keycloak
# is the one service other projects reach, through the host gateway, so it is published on every address.
set -euo pipefail

COMPOSE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${COMPOSE_DIR}/../.." && pwd)"

die() { printf '[keycloak-stack] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $# -ge 1 ]] || die "a command is required: up, down or down-volumes (see --help)"
case "$1" in
  -h|--help) sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  up|down|down-volumes) COMMAND="$1"; shift ;;
  *) die "unknown command: $1 (up, down or down-volumes)" ;;
esac
PROJECT=""
ENV_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --project)  PROJECT="${2:?--project requires a value}"; shift 2 ;;
    --env-file) ENV_ARGS=(--env-file "${2:?--env-file requires a value}"); shift 2 ;;
    --no-import) export KEYCLOAK_START_ARGS=start; shift ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[[ -n "${PROJECT}" ]] || die "--project is required"

# The realm import is bind-mounted relative to this variable (docker-compose.keycloak.yml).
export START_ENVECTOR_COMPOSE_DIR="${COMPOSE_DIR}"
compose() {
  docker compose --project-directory "${ROOT_DIR}" ${ENV_ARGS[@]+"${ENV_ARGS[@]}"} -p "${PROJECT}" \
    -f "${COMPOSE_DIR}/docker-compose.keycloak.yml" "$@"
}

case "${COMMAND}" in
down)         compose down >&2; exit 0 ;;
down-volumes) compose down -v >&2; exit 0 ;;
esac

config="$(compose config --format json)" || die "the Keycloak compose configuration does not render"
parsed="$(python3 -c 'import json,sys; k=json.load(sys.stdin)["services"]["keycloak"]; p=k["ports"][0]; print(p.get("host_ip") or "-", p["published"], k["environment"]["KC_HOSTNAME"])' <<<"${config}")" \
  || die "the Keycloak compose configuration has no published port or KC_HOSTNAME"
read -r host_ip host_port issuer_base <<<"${parsed}"
[[ "${host_ip}" == - && "${host_port}" =~ ^[1-9][0-9]*$ ]] || die "KEYCLOAK_HOST_PORT must be a fixed port number without an address (got '${host_ip}:${host_port}'): the issuer names it, and other projects reach Keycloak through the host gateway"

compose up -d >&2
for _ in $(seq 1 90); do
  if curl -fsS -o /dev/null "http://127.0.0.1:${host_port}/realms/master/.well-known/openid-configuration" 2>/dev/null; then
    printf 'KEYCLOAK_ISSUER_BASE=%s\nKEYCLOAK_BACKCHANNEL=http://host.docker.internal:%s\n' "${issuer_base%/}" "${host_port}"
    exit 0
  fi
  sleep 2
done
die "Keycloak did not answer on port ${host_port}; see: docker compose -p ${PROJECT} logs keycloak"
