#!/usr/bin/env bash
set -euo pipefail

# Allow the script to be customized by other wrappers (e.g., ./scripts/start_envector.sh)
ENABLE_PREFLIGHTS=${START_ENVECTOR_ENABLE_PREFLIGHTS:-true}
REQUIRE_LICENSE=${START_ENVECTOR_REQUIRE_LICENSE:-true}
CHECK_DOCKERHUB=${START_ENVECTOR_CHECK_DOCKERHUB:-true}
PROMPT_VERSION=${START_ENVECTOR_PROMPT_VERSION:-true}
EXTRA_COMPOSE_FILES="${START_ENVECTOR_EXTRA_COMPOSE_FILES:-}"

usage() {
  cat <<'USAGE'
Usage: ./start_envector.sh [options]

Options:
  --gpu                  Include docker-compose.gpu.yml
  --ca                   Include the shared local CA overlay (step-ca)
  --keycloak             Start the local Keycloak as compose project <project>-keycloak (keycloak_stack.sh)
                         first, and turn token auth on in envector-endpoint (docker-compose.auth.yml)
  --kms                  Start the KMS as compose project <project>-kms with kms_stack.sh in the exported HE_KMS_COMPOSE_DIR before
                         envector; it prints the KMS addresses and CA, also kept in .kms/<project>-kms.env.addresses.
                         Its secret manager is OpenBao, or Vault where the env file sets HE_KMS_SECRET_BACKEND=vault,
                         HE_KMS_SM_IMAGE and HE_KMS_SM_BIN
  --kms-bao              The same with OpenBao, whatever the env file says
  --kms-audit            Also the KMS audit pipeline (implies --kms)
  --kms-file FILE        Another KMS compose file for the KMS project, e.g. an HSM overlay (repeatable)
  --publish-address ADDR Publish the envector and KMS ports on ADDR instead of 127.0.0.1, for an SDK on
                         another host. Containers of other compose projects on this host then reach them too;
                         close that with a host firewall rule (DOCKER-USER), see docs/design/kms-compose-he-kms-stack-v1.md
  --audit                Include the audit overlay (implies --keycloak)
  --external-network     Include docker-compose.network.yml (pins default network
                         to external `ev_network`; create it first with
                         `docker network create ev_network`)
  --env-file FILE        Env file path (default: pwd/.env or override)
  --config               Print merged docker compose config and exit
  -p, --project NAME     Compose project name (optional)
  --num-compute N        Number of compute workers (CPU: scales envector-compute, GPU: enables up to N GPUs)
  --num-shaper N         Number of shaper workers (scales envector-shaper)
  --num-orchestrator N   Number of orchestrator workers (scales envector-orchestrator)
  --numa-auto            auto-detect NUMA topology and pin compute to a single
                         NUMA node's physical cores (support svcs to another node)
  --numa-heavy           like --numa-auto but for heavy-query workloads (high
                         nprobe): compute spans BOTH nodes' physical cores with
                         workers scaled to match (light queries: prefer --numa-auto)
  --set KEY=VAL          Inline env override (repeatable). You can also pass KEY=VAL directly.
  --down                 Stop and remove the stack, then its KMS and Keycloak projects (default action is up -d)
  --down-volumes         When used with --down, also remove named/anonymous volumes (-v), and the KMS
                         unseal shares and pins. With --keycloak/--audit the metadata Postgres uses a host
                         bind mount (${DOCKER_VOLUME_DIRECTORY:-./volumes}/pgdata) that survives -v; a full
                         reset deletes that path.
  --log-file PATH        Write compose logs to PATH after up -d
                         (default: ./docker-logs-<compose-project>.log)
  --no-log-file          Do not collect compose logs (logs are collected by default)
  --dry-run              Print the final command without executing
  -h, --help             Show this help and exit

Examples (run from this directory):
  ./start_envector.sh --gpu --set ENVECTOR_ENDPOINT_HOST_PORT=50055 --set VERSION_TAG=dev
  ./start_envector.sh --num-compute 4
  ./start_envector.sh --num-shaper 3
  ./start_envector.sh --numa-auto --num-compute 2
  ./start_envector.sh --kms
  ./start_envector.sh --kms-bao
  ./start_envector.sh --audit
  ./start_envector.sh --down
  ./start_envector.sh --config
USAGE
  if "$ENABLE_PREFLIGHTS"; then
    cat <<'USAGE'
Notes:
- Preflight checks verify Docker, Docker Hub access (cryptolabinc), and presence of ./token.jwt.
USAGE
  fi
  cat <<'USAGE'
- Relative paths for --env-file and --log-file are resolved from your current working directory (pwd).
- --config prints the fully-resolved docker compose configuration and does not start containers.
- Log collection runs as its own process group, keyed to the compose project; --down stops it.
- envector, the KMS and Keycloak are three compose projects that cannot reach each other except Keycloak;
  the SDK carries data between envector and the KMS. A rerun reuses what already runs.
USAGE
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMPOSE_DIR="${START_ENVECTOR_COMPOSE_DIR:-$script_dir}"
REPO_ROOT="${START_ENVECTOR_REPO_ROOT:-$(cd "${script_dir}/.." && pwd)}"
ORIG_PWD="$(pwd)"
PROJECT_DIR="${START_ENVECTOR_PROJECT_DIR:-}"

export START_ENVECTOR_COMPOSE_DIR="${COMPOSE_DIR}"
export START_ENVECTOR_REPO_ROOT="${REPO_ROOT}"

DEFAULT_ENV_FILE="${START_ENVECTOR_DEFAULT_ENV_FILE:-${ORIG_PWD}/.env}"
LOG_FILE="${START_ENVECTOR_DEFAULT_LOG_FILE:-}"
LOG_FILE_EXPLICIT=$([[ -n "$LOG_FILE" ]] && echo true || echo false)
ENV_FILE="$DEFAULT_ENV_FILE"

ENV_EXAMPLE_SOURCE="${START_ENVECTOR_ENV_EXAMPLE_SOURCE:-${COMPOSE_DIR}/.env.example}"
if [[ -n "$ENV_EXAMPLE_SOURCE" && "$ENV_EXAMPLE_SOURCE" != /* ]]; then
  ENV_EXAMPLE_SOURCE="${REPO_ROOT}/${ENV_EXAMPLE_SOURCE}"
fi

GPU=false
EXTERNAL_NETWORK=false
PROJECT=""
DOWN=false
DRY_RUN=false
NUM_COMPUTE=1
NUM_SHAPER=1
NUM_ORCHESTRATOR=1
NUMA_AUTO=false
ENV_OVERRIDES=()
DOWN_VOLUMES=false
NO_LOG_FILE=false
CONFIG_MODE=false
USE_ENV_FILE=true

# Optional service overlays.
CA=false
KEYCLOAK=false
KMS=false
KMS_BAO=false
AUDIT=false
KMS_AUDIT=false
KMS_FILES=()
PUBLISH_ADDRESS=""

has_inline_version=false
chosen_version=""

has_override_key() {
  local key="$1"
  local kv
  for kv in "${ENV_OVERRIDES[@]:-}"; do
    if [[ "${kv%%=*}" == "$key" ]]; then
      return 0
    fi
  done
  return 1
}

ensure_override() {
  local key="$1"
  local value="$2"
  if has_override_key "$key"; then
    return 0
  fi
  # Respect explicitly exported env vars in the parent shell.
  if [[ -n "${!key:-}" ]]; then
    return 0
  fi
  ENV_OVERRIDES+=("${key}=${value}")
}

propagate_version_tag() {
  local version="$1"
  [[ -n "$version" ]] || return 0
  ensure_override "VERSION_TAG" "$version"
  ensure_override "ENVECTOR_ENDPOINT_TAG" "$version"
  ensure_override "ENVECTOR_BACKEND_TAG" "$version"
  ensure_override "ENVECTOR_ORCHESTRATOR_TAG" "$version"
  ensure_override "ENVECTOR_SHAPER_TAG" "$version"
  ensure_override "ENVECTOR_COMPUTE_TAG" "$version"
}

# --- Preflight helpers ---
require_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "Docker not found. Please install Docker: https://docs.docker.com/get-docker/" >&2
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "Docker daemon is not reachable. Start Docker or fix permissions (e.g., add your user to the 'docker' group)." >&2
    exit 1
  fi
}

require_docker_compose_v2() {
  if docker compose version >/dev/null 2>&1; then
    return 0
  fi
  echo "Docker Compose v2 (the 'docker compose' CLI) is required. Install the Compose plugin: https://docs.docker.com/compose/install/" >&2
  exit 1
}

ensure_license() {
  local token_path="${COMPOSE_DIR}/token.jwt"
  if ! "$REQUIRE_LICENSE"; then
    return 0
  fi
  if [[ -f "${token_path}" ]]; then
    return 0
  fi
  echo "License file not found at Docker-mounted path: ${token_path}"
  read -rp "Enter path to your enVector license token.jwt: " src
  if [[ -z "${src}" || ! -f "${src}" ]]; then
    echo "License file not found: ${src:-<empty>}" >&2
    exit 1
  fi
  local src_abs
  src_abs=$(readlink -f "$src" 2>/dev/null || true)
  local dst_abs
  dst_abs=$(readlink -f "${COMPOSE_DIR}" 2>/dev/null || echo "${COMPOSE_DIR}")/token.jwt
  install -m 0644 "${src}" "${token_path}"
  if [[ -n "$src_abs" ]]; then
    echo "Copied license from: ${src_abs}"
  else
    echo "Copied license from: ${src}"
  fi
  echo "                to: ${dst_abs}"
}

prompt_version_if_needed() {
  if "$has_inline_version" || ! "$PROMPT_VERSION"; then
    return 0
  fi
  local default_tag="${VERSION_TAG:-latest}"
  local input
  read -rp "enVector version tag [${default_tag}]: " input || true
  if [[ -z "${input}" ]]; then
    chosen_version="${default_tag}"
  else
    chosen_version="${input}"
  fi
}

check_or_login_dockerhub() {
  if ! "$CHECK_DOCKERHUB"; then
    return 0
  fi
  local tag_for_check=${1:-latest}
  local image="cryptolabinc/envector-endpoint:${tag_for_check}"
  echo "Checking Docker Hub access for ${image} ... (this may take a few seconds)"
  if docker manifest inspect "${image}" >/dev/null 2>&1; then
    echo "Docker Hub access succeeded."
    return 0
  fi
  local pat="${DOCKERHUB_PAT:-}"
  echo "Access to enVector Images requires Docker Hub login."
  if [[ -z "${pat}" ]]; then
    echo "Enter a Docker Hub Personal Access Token (PAT) for user 'cltrial'."
    read -rsp "PAT: " pat
    echo
  fi
  if ! echo "${pat}" | docker login -u cltrial --password-stdin >/dev/null; then
    echo "Docker login failed. Please verify your PAT and try again." >&2
    exit 1
  fi
  echo "Rechecking access for ${image} ..."
  if ! docker manifest inspect "${image}" >/dev/null 2>&1; then
    echo "Cannot access ${image}. Check your PAT and network connectivity." >&2
    exit 1
  fi
  echo "Docker Hub access succeeded."
}

while (($#)); do
  case "$1" in
    --gpu)
      GPU=true; shift ;;
    --ca)
      CA=true; shift ;;
    --keycloak)
      KEYCLOAK=true; shift ;;
    --kms)
      KMS=true; shift ;;
    --kms-notls|--kms-bao-notls)
      echo "$1 is not available: the KMS starts control and crypto only with the lifecycle journal, which the no-TLS modes lack; use --kms or --kms-bao." >&2
      exit 1 ;;
    --kms-bao)
      KMS_BAO=true; shift ;;
    --kms-audit)
      KMS_AUDIT=true; shift ;;
    --kms-file)
      [[ $# -ge 2 ]] || { echo "--kms-file requires a path" >&2; exit 1; }
      KMS_FILES+=(-f "$([[ "$2" == /* ]] && echo "$2" || echo "${ORIG_PWD}/$2")"); shift 2 ;;
    --publish-address)
      [[ $# -ge 2 ]] || { echo "--publish-address requires an address" >&2; exit 1; }
      PUBLISH_ADDRESS="$2"; ENV_OVERRIDES+=("ENVECTOR_PUBLISH_ADDRESS=$2"); shift 2 ;;
    --audit)
      AUDIT=true; shift ;;
    --external-network)
      EXTERNAL_NETWORK=true; shift ;;
    --env-file)
      [[ $# -ge 2 ]] || { echo "--env-file requires a value" >&2; exit 1; }
      ENV_FILE="$2"; shift 2 ;;
    --config)
      CONFIG_MODE=true; shift ;;
    -p|--project)
      [[ $# -ge 2 ]] || { echo "--project requires a value" >&2; exit 1; }
      PROJECT="$2"; shift 2 ;;
    --num-compute|--num-es2c)
      [[ $# -ge 2 ]] || { echo "--num-compute requires a number" >&2; exit 1; }
      if ! [[ "$2" =~ ^[0-9]+$ ]]; then
        echo "--num-compute must be an integer" >&2; exit 1;
      fi
      NUM_COMPUTE="$2"; shift 2 ;;
    --num-shaper|--num-es2s)
      [[ $# -ge 2 ]] || { echo "--num-shaper requires a number" >&2; exit 1; }
      if ! [[ "$2" =~ ^[0-9]+$ ]]; then
        echo "--num-shaper must be an integer" >&2; exit 1;
      fi
      NUM_SHAPER="$2"; shift 2 ;;
    --num-orchestrator|--num-es2o)
      [[ $# -ge 2 ]] || { echo "--num-orchestrator requires a number" >&2; exit 1; }
      if ! [[ "$2" =~ ^[0-9]+$ ]]; then
        echo "--num-orchestrator must be an integer" >&2; exit 1;
      fi
      NUM_ORCHESTRATOR="$2"; shift 2 ;;
    --numa-auto)
      NUMA_AUTO=true; shift ;;
    --numa-heavy)
      # Heavy-query workload: place compute across both nodes' physical cores.
      # Light queries do better on a single node — see numa_autopin.sh.
      NUMA_AUTO=true; export ENVECTOR_COMPUTE_PROFILE=heavy; shift ;;
    --set)
      [[ $# -ge 2 ]] || { echo "--set requires KEY=VAL" >&2; exit 1; }
      ENV_OVERRIDES+=("$2"); shift 2 ;;
    --down)
      DOWN=true; shift ;;
    --down-volumes)
      DOWN_VOLUMES=true; shift ;;
    --dry-run)
      DRY_RUN=true; shift ;;
    --log-file)
      [[ $# -ge 2 ]] || { echo "--log-file requires a path" >&2; exit 1; }
      LOG_FILE="$2"; LOG_FILE_EXPLICIT=true; shift 2 ;;
    --no-log-file)
      NO_LOG_FILE=true; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *=*)
      ENV_OVERRIDES+=("$1"); shift ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1 ;;
  esac
done

if [[ ! -d "$COMPOSE_DIR" ]]; then
  echo "Compose directory not found: $COMPOSE_DIR" >&2
  exit 1
fi

# The audit service authorizes export principals against Keycloak.
if "$AUDIT"; then KEYCLOAK=true; fi
if "$KMS" && "$KMS_BAO"; then
  echo "Select one KMS secret manager: --kms or --kms-bao." >&2
  exit 1
fi
if "$KMS_AUDIT" && ! "$KMS_BAO"; then KMS=true; fi

if [[ -n "${ENV_FILE:-}" && "${ENV_FILE}" != /* ]]; then
  ENV_FILE="${ORIG_PWD}/${ENV_FILE}"
fi
COMPOSE_PROJECT_KEY="${PROJECT:-$(basename "${PROJECT_DIR:-$COMPOSE_DIR}")}"
COMPOSE_PROJECT_KEY="${COMPOSE_PROJECT_KEY//[^A-Za-z0-9._-]/_}"
if ! "$LOG_FILE_EXPLICIT"; then
  LOG_FILE="${ORIG_PWD}/docker-logs-${COMPOSE_PROJECT_KEY}.log"
fi
if [[ -n "${LOG_FILE:-}" && "${LOG_FILE}" != /* ]]; then
  LOG_FILE="${ORIG_PWD}/${LOG_FILE}"
fi
# Keyed to the compose project, not the log path, so any cwd or --log-file finds it.
LOG_PID_FILE="${TMPDIR:-/tmp}/envector-log-pipeline-$(id -u)-$(printf '%s|%s' "$PROJECT" "${PROJECT_DIR:-$COMPOSE_DIR}" | md5sum | cut -c1-16).pid"

# Kill a previously started log pipeline (whole process group: compose logs | tr | sed).
# The pid file path is on the leader's command line, so a stale pid file whose PGID has
# been reused by an unrelated process cannot make us kill that process.
stop_log_pipeline() {
  [[ -f "$LOG_PID_FILE" ]] || return 0
  local pgid
  pgid=$(cat "$LOG_PID_FILE" 2>/dev/null || true)
  if [[ "$pgid" =~ ^[0-9]+$ ]] \
     && ps -o args= -p "$pgid" 2>/dev/null | grep -qF -- "$LOG_PID_FILE"; then
    kill -- "-${pgid}" 2>/dev/null || true
  fi
  rm -f "$LOG_PID_FILE"
}

if ! "$DOWN"; then
  if [[ ! -f "$ENV_FILE" ]]; then
    if [[ -n "$ENV_EXAMPLE_SOURCE" && -f "$ENV_EXAMPLE_SOURCE" ]]; then
      mkdir -p "$(dirname "$ENV_FILE")"
      cp "$ENV_EXAMPLE_SOURCE" "$ENV_FILE"
      echo "Created env file from example: $ENV_FILE"
    else
      echo "Env file not found and no .env.example available: $ENV_FILE" >&2
      exit 1
    fi
  fi
else
  if [[ ! -f "$ENV_FILE" ]]; then
    USE_ENV_FILE=false
  fi
fi

# Keycloak runs in its own compose project, so an env file that still names it as keycloak:8080 would leave
# token checks without keys; the services reach it through the host.
if ! "$DOWN" && "$KEYCLOAK"; then
  stale="$({ printf '%s\n' "${ENV_OVERRIDES[@]:-}"; [[ ! -f "$ENV_FILE" ]] || cat "$ENV_FILE"; } \
    | sed -nE 's/^[[:space:]]*([A-Z0-9_]+)=["'"'"']?(.*\/\/)?keycloak:8080.*/\1/p' | sort -u | tr '\n' ' ')"
  if [[ -n "$stale" ]]; then
    echo "Point these at host.docker.internal:\${KEYCLOAK_HOST_PORT} instead of keycloak:8080, keeping any http:// they have (see .env.example): ${stale}" >&2
    exit 1
  fi
fi

# The KMS compose files read only HE_KMS_* names, and an env file copied from an old .env.example still names the
# KMS images from before the control/crypto rename; either would start a KMS that is not the configured one.
if ! "$DOWN" && { "$KMS" || "$KMS_BAO"; }; then
  old_names="$({ printf '%s\n' "${ENV_OVERRIDES[@]:-}"; [[ ! -f "$ENV_FILE" ]] || cat "$ENV_FILE"; env; } \
    | sed -nE 's/^[[:space:]]*(ENVECTOR_KMS_[A-Z0-9_]+)=.*/\1/p' | sort -u | tr '\n' ' ')"
  if [[ -n "$old_names" ]]; then
    echo "Rename these KMS settings to HE_KMS_<same suffix>, which is all the KMS reads: ${old_names}" >&2
    exit 1
  fi
  for pair in HE_KMS_IMAGE_NAME:envector-kms-control HE_KMS_CRYPTO_IMAGE_NAME:envector-kms-crypto; do
    IFS=: read -r key new_image <<<"$pair"
    image=""
    for kv in "${ENV_OVERRIDES[@]:-}"; do
      [[ "${kv%%=*}" == "$key" ]] && image="${kv#*=}"
    done
    image="${image:-${!key:-}}"
    if [[ -z "$image" && -f "$ENV_FILE" ]]; then
      image="$(sed -nE "s/^[[:space:]]*${key}=[\"']?([^\"'#[:space:]]*).*/\1/p" "$ENV_FILE" | tail -1)"
    fi
    if [[ "$image" =~ envector-kms(-tee)?$ ]]; then
      echo "${image} is a KMS image from before the KMS control/crypto rename; set ${key}=${image%envector-kms*}${new_image}" >&2
      exit 1
    fi
  done
fi

# A relative HE_KMS_COMPOSE_DIR is taken from where the script was started, like --env-file.
HE_KMS_COMPOSE_DIR="${HE_KMS_COMPOSE_DIR:-}"
if [[ -n "$HE_KMS_COMPOSE_DIR" && "$HE_KMS_COMPOSE_DIR" != /* ]]; then HE_KMS_COMPOSE_DIR="${ORIG_PWD}/${HE_KMS_COMPOSE_DIR}"; fi
if ! "$DOWN" && ! "$CONFIG_MODE" && ! "$DRY_RUN" && { "$KMS" || "$KMS_BAO"; } \
   && [[ -z "$HE_KMS_COMPOSE_DIR" || ! -x "${HE_KMS_COMPOSE_DIR}/kms_stack.sh" ]]; then
  echo "No kms_stack.sh in ${HE_KMS_COMPOSE_DIR}; export HE_KMS_COMPOSE_DIR as the KMS docker-compose directory (the env file does not set it)." >&2
  exit 1
fi

if ((${#ENV_OVERRIDES[@]})); then
  for kv in "${ENV_OVERRIDES[@]}"; do
    if [[ "$kv" == VERSION_TAG=* ]]; then
      has_inline_version=true
      chosen_version="${kv#VERSION_TAG=}"
      break
    fi
  done
fi

if ! "$DOWN" && ! "$CONFIG_MODE" && ! "$DRY_RUN" && "$ENABLE_PREFLIGHTS"; then
  require_docker
  require_docker_compose_v2
  probe_tag="${chosen_version:-${VERSION_TAG:-latest}}"
  check_or_login_dockerhub "${probe_tag}"
  ensure_license
  prompt_version_if_needed
fi

# --numa-auto: detect the host NUMA topology and export per-service cpuset env vars
# so compute is pinned to a single NUMA node's physical cores (support services to
# another node). Skipped for teardown/config/dry-run since no container starts.
if "$NUMA_AUTO" && ! "$DOWN" && ! "$CONFIG_MODE" && ! "$DRY_RUN"; then
  export ENVECTOR_NUM_COMPUTE="$NUM_COMPUTE"   # let numa_autopin partition per replica
  numa_autopin="${script_dir}/../scripts/numa/numa_autopin.sh"
  if [[ ! -f "$numa_autopin" ]]; then
    echo "Warning: ${numa_autopin} not found; starting without NUMA pinning." >&2
  elif numa_env="$(bash "$numa_autopin")"; then
    # numa_autopin.sh emits only `export KEY='value'` lines. Rather than eval the
    # whole blob, accept only lines matching the exact expected shape and export
    # KEY=value directly, so a corrupted/edited script can't inject shell code.
    # (KEY allows digits for the per-replica ENVECTOR_COMPUTE_CPUSET_<n> slices.)
    while IFS= read -r line; do
      [[ -z "$line" || "$line" == \#* ]] && continue
      if [[ "$line" =~ ^export\ (ENVECTOR_[A-Z0-9_]+|NUM_SEARCH_WORKERS)=\'([^\']*)\'$ ]]; then
        export "${BASH_REMATCH[1]}=${BASH_REMATCH[2]}"
      else
        echo "Warning: numa_autopin.sh emitted an unexpected line, ignoring: ${line}" >&2
      fi
    done <<< "$numa_env"
  else
    echo "Warning: numa_autopin.sh failed; starting without NUMA pinning." >&2
  fi
fi

effective_version_override=""
if [[ -n "$chosen_version" ]]; then
  effective_version_override="$chosen_version"
elif [[ -n "${VERSION_TAG:-}" ]]; then
  effective_version_override="${VERSION_TAG}"
fi
if [[ -n "$effective_version_override" ]]; then
  propagate_version_tag "$effective_version_override"
fi

compose_args=(
  -f "${COMPOSE_DIR}/docker-compose.envector.yml"
)

if "$GPU"; then
  compose_args+=( -f "${COMPOSE_DIR}/docker-compose.gpu.yml" )
fi

if "$DOWN"; then
  case " ${compose_args[*]} " in
    *" ${COMPOSE_DIR}/docker-compose.gpu.yml "*) : ;;
    *) compose_args+=( -f "${COMPOSE_DIR}/docker-compose.gpu.yml" ) ;;
  esac
fi

compose_args+=( -f "${COMPOSE_DIR}/docker-compose.infra.yml" )

# --- Optional service overlays (CA, auth, audit) ---
# On teardown, pull in every optional overlay so a bare `--down` removes the
# full stack. Missing files are skipped (see add_overlay below), so this stays
# safe for partial checkouts.
if "$DOWN"; then
  CA=true
  KEYCLOAK=true
  AUDIT=true
fi

overlay_required=true
if "$DOWN"; then
  overlay_required=false
fi

add_overlay() {
  local file_path="${COMPOSE_DIR}/$1"
  if [[ ! -f "$file_path" ]]; then
    if "$overlay_required"; then
      echo "Missing compose file: $file_path" >&2
      exit 1
    fi
    return
  fi
  compose_args+=( -f "$file_path" )
}

if "$CA"; then add_overlay "docker-compose.ca.yml"; fi
if "$KEYCLOAK"; then add_overlay "docker-compose.auth.yml"; fi
if "$AUDIT"; then add_overlay "docker-compose.audit.yml"; fi

if [[ -n "$EXTRA_COMPOSE_FILES" ]]; then
  while IFS= read -r extra_file; do
    [[ -z "$extra_file" ]] && continue
    compose_args+=( -f "$extra_file" )
  done <<< "$EXTRA_COMPOSE_FILES"
fi

# Keep the external-network overlay last so its `default` definition is the
# final authority over any `networks:` block in the overlays above (including
# anything injected via EXTRA_COMPOSE_FILES).
if "$EXTERNAL_NETWORK"; then
  compose_args+=( -f "${COMPOSE_DIR}/docker-compose.network.yml" )
fi

pushd "$COMPOSE_DIR" >/dev/null

cmd=( docker compose "${compose_args[@]}" )
if "$USE_ENV_FILE"; then
  cmd+=( --env-file "$ENV_FILE" )
fi
if [[ -n "$PROJECT_DIR" ]]; then
  cmd+=( --project-directory "$PROJECT_DIR" )
fi
if [[ -n "$PROJECT" ]]; then
  cmd+=( -p "$PROJECT" )
fi

if "$GPU"; then
  if "$DOWN"; then
    for i in 1 2 3; do
      cmd+=( --profile "gpu${i}" )
    done
  else
    if (( NUM_COMPUTE > 1 )); then
      max_extra=$(( NUM_COMPUTE - 1 ))
      if (( max_extra > 3 )); then
        echo "Requested --num-compute=$NUM_COMPUTE exceeds default GPU services (max 4). Enabling 4. Update compose files to extend." >&2
        max_extra=3
      fi
      for i in $(seq 1 "$max_extra"); do
        cmd+=( --profile "gpu${i}" )
      done
    fi
  fi
fi

if "$DOWN"; then
  for i in 1 2 3; do
    cmd+=( --profile "gpu${i}" )
  done
  cmd+=( down --remove-orphans )
  if "$DOWN_VOLUMES"; then
    cmd+=( -v )
  fi
elif "$CONFIG_MODE"; then
  cmd+=( config )
else
  cmd+=( up -d )
  if (( NUM_SHAPER > 1 )); then
    cmd+=( --scale "envector-shaper=${NUM_SHAPER}" )
  fi
  if ! "$GPU" && (( NUM_COMPUTE > 1 )); then
    cmd+=( --scale "envector-compute=${NUM_COMPUTE}" )
  fi
  if (( NUM_ORCHESTRATOR > 1 )); then
    cmd+=( --scale "envector-orchestrator=${NUM_ORCHESTRATOR}" )
  fi
fi

if "$DRY_RUN"; then
  if ((${#ENV_OVERRIDES[@]})); then
    echo "Env overrides: ${ENV_OVERRIDES[*]}"
  fi
  printf 'Command: '
  printf '%q ' "${cmd[@]}"
  echo
  popd >/dev/null
  exit 0
fi

# Build the base `docker compose ...` invocation (compose files + env-file + project)
# into the global COMPOSE_BASE array, shared by the post-scale pin step and log tailer.
build_compose_base() {
  COMPOSE_BASE=( docker compose "${compose_args[@]}" )
  if "$USE_ENV_FILE"; then COMPOSE_BASE+=( --env-file "$ENV_FILE" ); fi
  if [[ -n "$PROJECT_DIR" ]]; then COMPOSE_BASE+=( --project-directory "$PROJECT_DIR" ); fi
  if [[ -n "$PROJECT" ]]; then COMPOSE_BASE+=( -p "$PROJECT" ); fi
}

# --- KMS and Keycloak: compose projects of their own, up before envector and down after it ---
KMS_STATE_DIR="${COMPOSE_DIR}/.kms"
env_file_args=()
if "$USE_ENV_FILE"; then env_file_args=( --env-file "$ENV_FILE" ); fi
with_overrides() {
  (
    if ((${#ENV_OVERRIDES[@]})); then
      for kv in "${ENV_OVERRIDES[@]}"; do export "$kv"; done
    fi
    "$@"
  )
}
# The KMS project keeps its own env file, so the HE_KMS_* settings and PULL_POLICY of this one reach it as
# environment, resolved by compose's own interpolation.
kms_settings() {
  local keys k tmp
  [[ -f "$ENV_FILE" ]] || return 0
  keys="$(sed -nE 's/^[[:space:]]*((HE_KMS|KMS_API_TLS|KMS_CRYPTO_TLS|SM_TLS|STEP_CA)_[A-Z0-9_]*|PULL_POLICY|ENVECTOR_AUDIT_IMAGE_NAME|ENVECTOR_AUDIT_TAG)=.*/\1/p' "$ENV_FILE" | sort -u)"
  [[ -n "$keys" ]] || return 0
  tmp="$(mktemp)"
  { printf 'services:\n  settings:\n    image: scratch\n    environment:\n'
    for k in $keys; do printf '      %s: "${%s:-}"\n' "$k" "$k"; done; } >"$tmp"
  with_overrides docker compose -f "$tmp" --env-file "$ENV_FILE" config --format json | python3 -c \
    'import json,sys; [print(f"{k}={v}".replace("$$", "$")) for k, v in json.load(sys.stdin)["services"]["settings"]["environment"].items() if v]' \
    || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}
kms_stack() {
  local settings
  # Called inside $(...), where bash drops set -e, so the failure is returned by hand.
  settings="$(kms_settings)" || { echo "Could not resolve the HE_KMS_* settings of $ENV_FILE" >&2; return 1; }
  (
    while IFS= read -r kv; do [[ -z "$kv" ]] || export "$kv"; done <<<"$settings"
    # A Vault choice in the env file would override the OpenBao defaults --kms-bao gets from kms_stack.sh.
    if "$KMS_BAO"; then
      image="${HE_KMS_SM_IMAGE:-}"; image="${image##*/}"
      if [[ "${HE_KMS_SECRET_BACKEND:-}" == vault || "$image" == vault || "$image" == vault:* || "${HE_KMS_SM_BIN:-}" == vault ]]; then
        echo "--kms-bao: ignoring the Vault settings of $ENV_FILE (HE_KMS_SECRET_BACKEND, HE_KMS_SM_IMAGE, HE_KMS_SM_BIN)" >&2
        [[ "${HE_KMS_SECRET_BACKEND:-}" != vault ]] || unset HE_KMS_SECRET_BACKEND
        [[ "$image" != vault && "$image" != vault:* ]] || unset HE_KMS_SM_IMAGE
        [[ "${HE_KMS_SM_BIN:-}" != vault ]] || unset HE_KMS_SM_BIN
      fi
    fi
    if [[ -n "${kms_issuer:-}" ]]; then
      export HE_KMS_AUTH_OIDC_ISSUER="${HE_KMS_AUTH_OIDC_ISSUER:-${kms_issuer}}"
      export HE_KMS_AUTH_JWKS_URL="${HE_KMS_AUTH_JWKS_URL:-${kms_jwks}}"
      export HE_KMS_AUTH_ALLOWED_AUDIENCES="${HE_KMS_AUTH_ALLOWED_AUDIENCES:-envector-api}"
    fi
    with_overrides "${HE_KMS_COMPOSE_DIR}/kms_stack.sh" "$@" --project "$KMS_PROJECT" --env-file "$KMS_ENV"
  )
}
if "$KEYCLOAK" || "$KMS" || "$KMS_BAO" || "$DOWN"; then
  build_compose_base
  stack_project="$(with_overrides "${COMPOSE_BASE[@]}" config | sed -n 's/^name: //p' | head -n1)"
  [[ -n "$stack_project" ]] || { echo "Could not resolve the compose project name" >&2; exit 1; }
  KC_PROJECT="${stack_project}-keycloak"
  KMS_PROJECT="${stack_project}-kms"
  KMS_ENV="${KMS_STATE_DIR}/${KMS_PROJECT}.env"
  if "$DOWN" && [[ -f "$KMS_ENV" && ( -z "$HE_KMS_COMPOSE_DIR" || ! -x "$HE_KMS_COMPOSE_DIR/kms_stack.sh" ) ]]; then
    echo "Export HE_KMS_COMPOSE_DIR to stop the KMS stack" >&2
    exit 1
  fi
fi

if ! "$DOWN" && ! "$CONFIG_MODE"; then
  if "$KEYCLOAK"; then
    # Without KMS, envector's own realm envector; with KMS, the KMS's realm he-kms, which the seed makes
    # (seed_local_keycloak_users.sh --kms) and envector shares.
    kc_realm=envector kc_args=()
    if "$KMS" || "$KMS_BAO"; then
      kc_realm=he-kms kc_args=(--no-import)
      grep -qE '^[[:space:]]*HE_KMS_ROLES_CLIENT_SECRET=.+' "$ENV_FILE" || {
        echo "Set HE_KMS_ROLES_CLIENT_SECRET in ${ENV_FILE} (e.g. openssl rand -hex 32): the KMS and the seed share it" >&2
        exit 1
      }
    fi
    # The seed and token scripts read KEYCLOAK_REALM from the env file, so it must name this realm.
    # Compose reads KEYCLOAK_REALM=he-kms, "he-kms" and 'he-kms' alike.
    env_realm="$(sed -nE "s/^[[:space:]]*KEYCLOAK_REALM=[\"']?([^\"'[:space:]#]*).*/\\1/p" "$ENV_FILE" | tail -n1)"
    if [[ -n "$env_realm" && "$env_realm" != "$kc_realm" ]]; then
      echo "Set KEYCLOAK_REALM=${kc_realm} in ${ENV_FILE}: enVector alone uses its realm envector, with --kms the KMS realm he-kms" >&2
      exit 1
    fi
    ENV_OVERRIDES+=("KEYCLOAK_REALM=${kc_realm}")
    kc_out="$(with_overrides "${COMPOSE_DIR}/keycloak_stack.sh" up --project "$KC_PROJECT" ${env_file_args[@]+"${env_file_args[@]}"} ${kc_args[@]+"${kc_args[@]}"})"
    kms_issuer="$(sed -n 's/^KEYCLOAK_ISSUER_BASE=//p' <<<"$kc_out")/realms/${kc_realm}"
    kms_jwks="$(sed -n 's/^KEYCLOAK_BACKCHANNEL=//p' <<<"$kc_out")/realms/${kc_realm}/protocol/openid-connect/certs"
    echo "Keycloak (${KC_PROJECT}): issuer ${kms_issuer}"
  fi
  if "$KMS" || "$KMS_BAO"; then
    kms_args=( --kms )
    if "$KMS_BAO"; then kms_args=( --kms-bao ); fi
    if "$KMS_AUDIT"; then kms_args+=( --kms-audit ); fi
    if [[ -n "$PUBLISH_ADDRESS" ]]; then kms_args+=( --publish-address "$PUBLISH_ADDRESS" ); fi
    mkdir -p "$KMS_STATE_DIR"
    kms_out="$(kms_stack up "${kms_args[@]}" ${KMS_FILES[@]+"${KMS_FILES[@]}"})"
    printf '%s\n' "$kms_out" >"${KMS_ENV}.addresses"
    echo "KMS (${KMS_PROJECT}), also in ${KMS_ENV}.addresses:"
    sed 's/^/  /' <<<"$kms_out"
  fi
fi

(
  set -euo pipefail
  if ((${#ENV_OVERRIDES[@]})); then
    for kv in "${ENV_OVERRIDES[@]}"; do
      export "$kv"
    done
  fi
  "${cmd[@]}"
) || envector_rc=$?
if ! "$DOWN" && ((${envector_rc:-0})); then exit "$envector_rc"; fi

if "$DOWN"; then
  stack_down=down
  if "$DOWN_VOLUMES"; then stack_down=down-volumes; fi
  if [[ -f "$KMS_ENV" ]]; then kms_stack "$stack_down"; fi
  rm -f "${KMS_ENV}.addresses"
  if [[ -x "${COMPOSE_DIR}/keycloak_stack.sh" ]]; then
    with_overrides "${COMPOSE_DIR}/keycloak_stack.sh" "$stack_down" --project "$KC_PROJECT" ${env_file_args[@]+"${env_file_args[@]}"}
  fi
  if ((${envector_rc:-0})); then exit "$envector_rc"; fi
fi

# --numa-auto per-replica CPU pinning: `--scale` gives every compute replica the same
# cpuset (compose can't template a per-replica one), so numa_autopin.sh exports one
# ENVECTOR_COMPUTE_CPUSET_<n> per replica (only under --numa-auto) and we apply each with
# `docker update` here — mapping slices to replicas by the container's compose ordinal
# (docker's listing order is not the replica order, so we key on the container name).
if ! "$DOWN" && ! "$CONFIG_MODE" && ! "$GPU" && (( NUM_COMPUTE > 1 )) \
   && [[ -n "${ENVECTOR_COMPUTE_CPUSET_1:-}" ]]; then
  build_compose_base
  compute_cid=()   # indexed by replica ordinal (numeric → plain indexed array)
  while read -r cid; do
    [[ -z "$cid" ]] && continue
    cname=$(docker inspect --format '{{.Name}}' "$cid" 2>/dev/null) || continue
    ord=${cname##*-}   # trailing ordinal of <project>-envector-compute-<n>
    [[ "$ord" =~ ^[0-9]+$ ]] && compute_cid[$ord]="$cid"
  done < <("${COMPOSE_BASE[@]}" ps -q envector-compute 2>/dev/null)
  quota="${ENVECTOR_COMPUTE_CPUS_PER_REPLICA:-}"
  for ((r = 1; r <= NUM_COMPUTE; r++)); do
    slice_var="ENVECTOR_COMPUTE_CPUSET_${r}"
    slice="${!slice_var:-}"
    cid="${compute_cid[$r]:-}"
    if [[ -z "$slice" || -z "$cid" ]]; then
      echo "Warning: no container/slice for compute replica ${r}; skipping its CPU pinning." >&2
      continue
    fi
    upd=( docker update --cpuset-cpus "$slice" )
    [[ -n "$quota" ]] && upd+=( --cpus "$quota" )
    upd+=( "$cid" )
    if "${upd[@]}" >/dev/null 2>&1; then
      echo "Pinned compute replica ${r} to CPUs ${slice}${quota:+ (cpus=${quota})}"
    else
      echo "Warning: failed to pin compute replica ${r} to CPUs ${slice}" >&2
    fi
  done
fi

if "$DOWN"; then
  stop_log_pipeline
fi

if ! "$DOWN" && ! "$CONFIG_MODE" && ! "$NO_LOG_FILE"; then
  stop_log_pipeline
  mkdir -p "$(dirname "$LOG_FILE")"
  : > "$LOG_FILE"
  build_compose_base
  log_cmd=( "${COMPOSE_BASE[@]}" )
  if "$GPU" && (( NUM_COMPUTE > 1 )); then
    max_extra=$(( NUM_COMPUTE - 1 ))
    (( max_extra > 3 )) && max_extra=3
    for i in $(seq 1 "$max_extra"); do
      log_cmd+=( --profile "gpu${i}" )
    done
  fi
  (
    set -euo pipefail
    if ((${#ENV_OVERRIDES[@]})); then
      for kv in "${ENV_OVERRIDES[@]}"; do
        export "$kv"
      done
    fi
    setsid bash -c '
      pid_file=$1; log_file=$2; shift 2
      printf "%s\n" "$$" > "$pid_file"
      "$@" logs -f --no-color 2>&1 \
        | tr -d "\000" \
        | tr "\r" "\n" \
        | sed -u -e "s/\x1b\[[0-9;]*[A-Za-z]//g" \
        > "$log_file"
    ' bash "$LOG_PID_FILE" "$LOG_FILE" "${log_cmd[@]}" </dev/null >/dev/null 2>&1 &
  )
  # The pid file is written by the detached pipeline, so give it a moment to appear.
  for _ in $(seq 20); do
    [[ -s "$LOG_PID_FILE" ]] && break
    sleep 0.1
  done
  echo "Logging to: $LOG_FILE (stop with --down, or pass --no-log-file to skip)"
fi

popd >/dev/null
echo "Done."
