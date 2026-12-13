#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./scripts/auth/seed_local_keycloak_users.sh [options]

Makes envector's accounts. Which realm depends on whether envector runs with KMS:
  without KMS  envector's own realm envector, which Keycloak imports from
               docker-compose/keycloak/import/envector-realm.json:
               security, ops, app, app-a, app-b, audit-only, audit-exporter
  --kms        the KMS's realm he-kms: the KMS seed ($HE_KMS_COMPOSE_DIR/../scripts/auth/seed_local_keycloak_users.sh)
               makes it from the KMS's default realm file with its accounts, and this seed adds envector's part:
               envector-cli and its client scopes (from envector-realm.json), the realm roles security, ops and app,
               /envector-users, and the accounts security, ops, app, app-a, app-b with their KMS roles. The KMS must be
               up: security makes the tenant role rekeyer (key.rekey only) through the KMS role API, and app, app-a,
               app-b get it, so they can generate, decrypt and rekey without tenant-manager (development and test).
               Needs HE_KMS_ROLES_CLIENT_SECRET, the secret the KMS uses, and the KMS address and CA in the
               environment (HE_KMS_HTTP_ADDRESS, HE_KMS_CA_FILE: source .kms/<project>-kms.env.addresses).

Options:
  --scheme SCHEME     URL scheme: http (default) or https
  --host HOST           Keycloak host (default: localhost)
  --port PORT           Keycloak host port (default: $KEYCLOAK_HOST_PORT or 8082)
  --realm NAME          Target realm to seed (default: $KEYCLOAK_REALM or envector; he-kms with --kms)
  --kms                 envector runs with KMS: seed the KMS's realm he-kms (see above)
  --kms-address H:P     KMS HTTP API address (default: $HE_KMS_HTTP_ADDRESS)
  --kms-cacert PATH     CA of the KMS API certificate (default: $HE_KMS_CA_FILE)
  --key-deleter         With --kms, for development and test only: also make the tenant role key-deleter
                        (key.delete only) in Keycloak and give it to app, app-a, app-b, so their tests can delete the
                        keys they make. No default KMS role deletes keys. Without it a rerun takes the role off them.
                        Always on in GitHub Actions (GITHUB_ACTIONS=true).
  --admin-user NAME     Bootstrap admin username (default: $KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME or kcadmin)
  --admin-pass VALUE    Bootstrap admin password (default: $KEYCLOAK_BOOTSTRAP_ADMIN_PASSWORD or kcadmin)
  --user-password PASS  Password to assign to seeded users (default: $KEYCLOAK_LOCAL_USER_PASSWORD or password)
  --tenant-id VALUE     tenant of the seeded tenant accounts, the group /tenants/VALUE (default: $KEYCLOAK_LOCAL_TENANT_ID or tenant-a)
  --cacert PATH       CA certificate to trust for TLS
  --resolve VALUE      curl --resolve value such as keycloak.local.test:443:192.168.49.2
  --insecure          Skip TLS certificate verification (useful for local CA bootstrap)
  --timeout SECONDS     Wait timeout for realm readiness (default: 60)
  --keep-bootstrap-admin
                        Keep the temporary bootstrap admin of the master realm (development and tests only).
                        Without it the seed deletes that account when it is done: Keycloak's account is temporary
                        (https://www.keycloak.org/server/bootstrap-admin-recovery). Seeding again then needs
                        a new temporary admin from `kc.sh bootstrap-admin user`.
  -h, --help            Show this help
EOF
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

json_backend=""
python_cmd=""

setup_json_backend() {
  if command -v jq >/dev/null 2>&1; then
    json_backend="jq"
    return
  fi
  if command -v python3 >/dev/null 2>&1; then
    json_backend="python"
    python_cmd="$(command -v python3)"
    return
  fi
  if command -v python >/dev/null 2>&1; then
    json_backend="python"
    python_cmd="$(command -v python)"
    return
  fi

  echo "Missing required command: jq or python3 or python" >&2
  exit 1
}

json_get_field() {
  local payload="$1"
  local field_name="$2"

  if [[ "$json_backend" == "jq" ]]; then
    jq -r --arg field "$field_name" '.[$field] // empty' <<<"$payload"
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

field = sys.argv[1]
data = json.load(sys.stdin)
value = data.get(field, "")
if value is None:
    value = ""
if value != "":
    print(value)
' "$field_name"
}

json_first_array_field() {
  local payload="$1"
  local field_name="$2"

  if [[ "$json_backend" == "jq" ]]; then
    jq -r --arg field "$field_name" '.[0][$field] // empty' <<<"$payload"
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

field = sys.argv[1]
data = json.load(sys.stdin)
value = ""
if isinstance(data, list) and data:
    item = data[0]
    if isinstance(item, dict):
        value = item.get(field, "")
if value is None:
    value = ""
if value != "":
    print(value)
' "$field_name"
}

json_error_description_equals() {
  local payload="$1"
  local expected="$2"

  if [[ "$json_backend" == "jq" ]]; then
    jq -e --arg expected "$expected" '.error_description == $expected' <<<"$payload" >/dev/null
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

expected = sys.argv[1]
data = json.load(sys.stdin)
sys.exit(0 if isinstance(data, dict) and data.get("error_description") == expected else 1)
' "$expected"
}

json_role_names() {
  local payload="$1"

  if [[ "$json_backend" == "jq" ]]; then
    jq -r '.[].name' <<<"$payload"
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(0)
for item in data:
    if isinstance(item, dict):
        name = item.get("name")
        if name:
            print(name)
'
}

json_wrap_array() {
  local payload="$1"

  if [[ "$json_backend" == "jq" ]]; then
    jq -cs '.' <<<"$payload"
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

data = json.load(sys.stdin)
print(json.dumps([data], separators=(",", ":")))
'
}

json_find_named_object() {
  local payload="$1"
  local name="$2"

  if [[ "$json_backend" == "jq" ]]; then
    jq -c --arg name "$name" 'map(select(.name == $name)) | .[0] // empty' <<<"$payload"
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

target = sys.argv[1]
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(0)
for item in data:
    if isinstance(item, dict) and item.get("name") == target:
        print(json.dumps(item, separators=(",", ":")))
        break
' "$name"
}

json_make_name_object() {
  local name="$1"

  if [[ "$json_backend" == "jq" ]]; then
    jq -cn --arg name "$name" '{name: $name}'
    return
  fi

  "$python_cmd" -c '
import json
import sys

print(json.dumps({"name": sys.argv[1]}, separators=(",", ":")))
' "$name"
}

json_csv_to_array() {
  local csv="$1"

  if [[ "$json_backend" == "jq" ]]; then
    jq -nc --arg csv "$csv" '($csv | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)))'
    return
  fi

  "$python_cmd" -c '
import json
import sys

values = [part.strip() for part in sys.argv[1].split(",")]
values = [value for value in values if value]
print(json.dumps(values, separators=(",", ":")))
' "$csv"
}

json_object_array_contains_name() {
  local payload="$1"
  local name="$2"

  if [[ "$json_backend" == "jq" ]]; then
    jq -e --arg name "$name" '.[] | select(.name == $name)' <<<"$payload" >/dev/null
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

target = sys.argv[1]
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(1)
found = any(isinstance(item, dict) and item.get("name") == target for item in data)
sys.exit(0 if found else 1)
' "$name"
}

json_string_array_contains() {
  local payload="$1"
  local value="$2"

  if [[ "$json_backend" == "jq" ]]; then
    jq -e --arg value "$value" '.[] | select(. == $value)' <<<"$payload" >/dev/null
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

target = sys.argv[1]
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(1)
found = any(item == target for item in data)
sys.exit(0 if found else 1)
' "$value"
}

json_string_array_lines() {
  local payload="$1"

  if [[ "$json_backend" == "jq" ]]; then
    jq -r '.[]' <<<"$payload"
    return
  fi

  printf '%s' "$payload" | "$python_cmd" -c '
import json
import sys

data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(0)
for item in data:
    if item is None:
        continue
    print(item)
'
}

json_make_user_payload() {
  local username="$1"
  local email="$2"
  local first_name="$3"
  local last_name="$4"

  if [[ "$json_backend" == "jq" ]]; then
    jq -n \
      --arg username "$username" \
      --arg email "$email" \
      --arg first_name "$first_name" \
      --arg last_name "$last_name" \
      '{
        username: $username,
        email: $email,
        firstName: $first_name,
        lastName: $last_name,
        enabled: true,
        emailVerified: true
      }'
    return
  fi

  "$python_cmd" -c '
import json
import sys

print(json.dumps({
    "username": sys.argv[1],
    "email": sys.argv[2],
    "firstName": sys.argv[3],
    "lastName": sys.argv[4],
    "enabled": True,
    "emailVerified": True,
}, separators=(",", ":")))
' "$username" "$email" "$first_name" "$last_name"
}

json_make_password_payload() {
  local password_value="$1"

  if [[ "$json_backend" == "jq" ]]; then
    jq -n --arg value "$password_value" '{type: "password", temporary: false, value: $value}'
    return
  fi

  "$python_cmd" -c '
import json
import sys

print(json.dumps({
    "type": "password",
    "temporary": False,
    "value": sys.argv[1],
}, separators=(",", ":")))
' "$password_value"
}

# json_kms_profile REALM_FILE: the KMS seed's --profile for envector: envector-cli and the client scopes it names.
json_kms_profile() {
  if [[ "$json_backend" == "jq" ]]; then
    jq -c '[.clients[] | select(.clientId == "envector-cli")] as $c
      | ($c[0].defaultClientScopes + $c[0].optionalClientScopes) as $n
      | {clientScopes: [.clientScopes[] | select(.name as $x | $n | index($x))], clients: $c}' "$1"
    return
  fi
  "$python_cmd" -c '
import json
import sys

r = json.load(open(sys.argv[1]))
c = [x for x in r["clients"] if x["clientId"] == "envector-cli"]
n = set(c[0].get("defaultClientScopes", []) + c[0].get("optionalClientScopes", []))
print(json.dumps({"clientScopes": [x for x in r["clientScopes"] if x["name"] in n], "clients": c}, separators=(",", ":")))
' "$1"
}

find_docker_cmd() {
  if command -v docker >/dev/null 2>&1; then
    command -v docker
    return
  fi
  for candidate in /usr/local/bin/docker /opt/homebrew/bin/docker /Applications/Docker.app/Contents/Resources/bin/docker; do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  return 1
}

format_host_for_url() {
  local value="$1"
  if [[ "$value" == *:* && "$value" != \[*\] ]]; then
    printf '[%s]\n' "$value"
    return
  fi
  printf '%s\n' "$value"
}

is_loopback_host() {
  case "$1" in
    127.0.0.1|localhost|::1)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

scheme="${KEYCLOAK_SCHEME:-http}"
host="${KEYCLOAK_HOST:-localhost}"
port="${KEYCLOAK_HOST_PORT:-8082}"
realm="${KEYCLOAK_REALM:-envector}"
admin_user="${KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME:-kcadmin}"
admin_pass="${KEYCLOAK_BOOTSTRAP_ADMIN_PASSWORD:-kcadmin}"
user_password="${KEYCLOAK_LOCAL_USER_PASSWORD:-password}"
tenant_id="${KEYCLOAK_LOCAL_TENANT_ID:-tenant-a}"
timeout_seconds=60
ca_cert=""
resolve_value=""
insecure=false
forward_local_http_as_https="${KEYCLOAK_FORWARD_LOCAL_HTTP_AS_HTTPS:-true}"
keep_bootstrap_admin=false
kms=false
key_deleter=false
kms_address="${HE_KMS_HTTP_ADDRESS:-}"
kms_cacert="${HE_KMS_CA_FILE:-}"

while (($#)); do
  case "$1" in
    --scheme)
      [[ $# -ge 2 ]] || { echo "--scheme requires a value" >&2; exit 1; }
      scheme="$2"
      shift 2
      ;;
    --host)
      [[ $# -ge 2 ]] || { echo "--host requires a value" >&2; exit 1; }
      host="$2"
      shift 2
      ;;
    --port)
      [[ $# -ge 2 ]] || { echo "--port requires a value" >&2; exit 1; }
      port="$2"
      shift 2
      ;;
    --realm)
      [[ $# -ge 2 ]] || { echo "--realm requires a value" >&2; exit 1; }
      realm="$2"
      shift 2
      ;;
    --admin-user)
      [[ $# -ge 2 ]] || { echo "--admin-user requires a value" >&2; exit 1; }
      admin_user="$2"
      shift 2
      ;;
    --admin-pass)
      [[ $# -ge 2 ]] || { echo "--admin-pass requires a value" >&2; exit 1; }
      admin_pass="$2"
      shift 2
      ;;
    --user-password)
      [[ $# -ge 2 ]] || { echo "--user-password requires a value" >&2; exit 1; }
      user_password="$2"
      shift 2
      ;;
    --tenant-id)
      [[ $# -ge 2 ]] || { echo "--tenant-id requires a value" >&2; exit 1; }
      tenant_id="$2"
      shift 2
      ;;
    --cacert)
      [[ $# -ge 2 ]] || { echo "--cacert requires a value" >&2; exit 1; }
      ca_cert="$2"
      shift 2
      ;;
    --resolve)
      [[ $# -ge 2 ]] || { echo "--resolve requires a value" >&2; exit 1; }
      resolve_value="$2"
      shift 2
      ;;
    --insecure)
      insecure=true
      shift
      ;;
    --timeout)
      [[ $# -ge 2 ]] || { echo "--timeout requires a value" >&2; exit 1; }
      timeout_seconds="$2"
      shift 2
      ;;
    --key-deleter)
      key_deleter=true
      shift
      ;;
    --keep-bootstrap-admin)
      keep_bootstrap_admin=true
      shift
      ;;
    --kms-address)
      [[ $# -ge 2 ]] || { echo "--kms-address requires a value" >&2; exit 1; }
      kms_address="$2"
      shift 2
      ;;
    --kms-cacert)
      [[ $# -ge 2 ]] || { echo "--kms-cacert requires a value" >&2; exit 1; }
      kms_cacert="$2"
      shift 2
      ;;
    --kms)
      kms=true
      realm=he-kms
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      echo "Unexpected argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

require_cmd curl
setup_json_backend

case "$scheme" in
  http|https) ;;
  *)
    echo "--scheme must be one of: http, https" >&2
    exit 1
    ;;
esac

curl_common=(-fsS)
curl_no_fail=(-sS)
if "$insecure"; then
  curl_common+=(-k)
  curl_no_fail+=(-k)
fi
if [[ "$scheme" == "http" ]] && [[ "$forward_local_http_as_https" == "true" ]] && is_loopback_host "$host"; then
  curl_common+=(-H "X-Forwarded-Proto: https")
  curl_no_fail+=(-H "X-Forwarded-Proto: https")
fi
if [[ -n "$ca_cert" ]]; then
  curl_common+=(--cacert "$ca_cert")
  curl_no_fail+=(--cacert "$ca_cert")
fi
if [[ -n "$resolve_value" ]]; then
  curl_common+=(--resolve "$resolve_value")
  curl_no_fail+=(--resolve "$resolve_value")
fi

base_url="${scheme}://$(format_host_for_url "$host"):${port}"
realm_ready_url="${base_url}/realms/${realm}/.well-known/openid-configuration"
admin_token_url="${base_url}/realms/master/protocol/openid-connect/token"
admin_api="${base_url}/admin/realms/${realm}"

find_keycloak_container_by_port() {
  local host_port="$1"
  docker ps --format '{{.Names}}\t{{.Ports}}' | awk -F'\t' -v port="$host_port" '
    $2 ~ ("0.0.0.0:" port "->8080/tcp") || $2 ~ ("\\[::\\]:" port "->8080/tcp") { print $1; exit }
  '
}

seed_via_container_kcadm() {
  if "$kms"; then
    echo "--kms seeds through the Admin API over HTTPS; pass --scheme https (and --cacert) instead" >&2
    return 1
  fi
  local docker_cmd
  docker_cmd="$(find_docker_cmd)" || {
    echo "Missing required command: docker" >&2
    return 1
  }

  local container
  container="$("$docker_cmd" ps --format '{{.Names}}\t{{.Ports}}' | awk -F'\t' -v host_port="$port" '
    $2 ~ ("0.0.0.0:" host_port "->8080/tcp") || $2 ~ ("\\[::\\]:" host_port "->8080/tcp") { print $1; exit }
  ')"
  if [[ -z "$container" ]]; then
    echo "Failed to locate Keycloak container bound to host port ${port}" >&2
    return 1
  fi

  "$docker_cmd" exec -i "$container" bash -s <<EOF
set -euo pipefail
KC=/opt/keycloak/bin/kcadm.sh
\$KC config credentials --server http://127.0.0.1:8080 --realm master --user "${admin_user}" --password "${admin_pass}" >/dev/null
realm="${realm}"
pw="${user_password}"
default_tenant="${tenant_id}"

lookup_user_id() {
  # kcadm's CSV has no header line; exact=true keeps app from matching app-a.
  "\$KC" get users -r "\$realm" -q username="\$1" -q exact=true --fields id --format csv --noquotes 2>/dev/null | head -n1
}

ensure_realm_role() {
  local role_name="\$1"
  if ! "\$KC" get "roles/\$role_name" -r "\$realm" >/dev/null 2>&1; then
    "\$KC" create roles -r "\$realm" -s name="\$role_name" >/dev/null
  fi
}

# tenant_group T: the id of /tenants/T, made with tenant_id=T if missing.
tenant_group() {
  local gid parent
  gid="\$("\$KC" get "group-by-path/tenants/\$1" -r "\$realm" --fields id --format csv --noquotes 2>/dev/null | tail -n1)"
  if [[ -z "\$gid" ]]; then
    parent="\$("\$KC" get group-by-path/tenants -r "\$realm" --fields id --format csv --noquotes | tail -n1)"
    gid="\$("\$KC" create "groups/\$parent/children" -r "\$realm" -s name="\$1" -s "attributes.tenant_id=[\"\$1\"]" -i)"
  fi
  printf '%s\n' "\$gid"
}

# ensure_user USERNAME EMAIL FIRST LAST PRINCIPAL ENVECTOR_ROLES KMS_ROLES TENANT: envector's roles are realm roles, the KMS
# roles client roles of he-kms (the KMS role model). A tenant account is in /tenants/TENANT, a global one (no tenant_id) for TENANT "-".
ensure_user() {
  local username="\$1" email="\$2" first="\$3" last="\$4" principal="\$5" roles_csv="\$6" kms_csv="\$7" tenant="\${8:-\$default_tenant}"
  local uid
  uid="\$(lookup_user_id "\$username")"
  if [[ -z "\$uid" ]]; then
    "\$KC" create users -r "\$realm" \
      -s username="\$username" \
      -s enabled=true \
      -s email="\$email" \
      -s emailVerified=true \
      -s firstName="\$first" \
      -s lastName="\$last" >/dev/null 2>&1 || true
    uid="\$(lookup_user_id "\$username")"
  else
    "\$KC" update "users/\$uid" -r "\$realm" \
      -s username="\$username" \
      -s enabled=true \
      -s email="\$email" \
      -s emailVerified=true \
      -s firstName="\$first" \
      -s lastName="\$last" >/dev/null
  fi
  "\$KC" set-password -r "\$realm" --username "\$username" --new-password "\$pw" >/dev/null
  IFS=, read -ra roles <<< "\$roles_csv"
  for role in "\${roles[@]}"; do
    role="\$(echo "\$role" | xargs)"
    [[ -n "\$role" ]] || continue
    "\$KC" add-roles -r "\$realm" --uusername "\$username" --rolename "\$role" >/dev/null
  done
  IFS=, read -ra kms_roles <<< "\$kms_csv"
  for role in "\${kms_roles[@]}"; do
    "\$KC" add-roles -r "\$realm" --uusername "\$username" --cclientid he-kms --rolename "\$role" >/dev/null
  done
  local gid
  if [[ "\$tenant" != - ]]; then
    gid="\$(tenant_group "\$tenant")"
    "\$KC" update "users/\$uid/groups/\$gid" -r "\$realm" -s realm="\$realm" -s userId="\$uid" -s groupId="\$gid" -n >/dev/null
  else
    # A global KMS account is also in its role's group (/system-admin, /security, /system-auditor), which KMS checks.
    for role in "\${kms_roles[@]}"; do
      gid="\$("\$KC" get "group-by-path/\$role" -r "\$realm" --fields id --format csv --noquotes 2>/dev/null | tail -n1)"
      [[ -z "\$gid" ]] || "\$KC" update "users/\$uid/groups/\$gid" -r "\$realm" -s realm="\$realm" -s userId="\$uid" -s groupId="\$gid" -n >/dev/null
    done
  fi
  # An envector-only account (no KMS role) is in /envector-users, whose members the security account manages.
  if [[ -z "\$kms_csv" && -n "\$roles_csv" ]]; then
    gid="\$(group_id envector-users)"
    "\$KC" update "users/\$uid/groups/\$gid" -r "\$realm" -s realm="\$realm" -s userId="\$uid" -s groupId="\$gid" -n >/dev/null
  fi
  # envector's admin group, through which Keycloak lets the security account manage envector's users. It is not
  # KMS's /security, whose members a KMS system-admin chooses.
  if [[ ",\$roles_csv," == *,security,* ]]; then
    gid="\$(group_id envector-security)"
    "\$KC" update "users/\$uid/groups/\$gid" -r "\$realm" -s realm="\$realm" -s userId="\$uid" -s groupId="\$gid" -n >/dev/null
  fi
}

group_id() {
  "\$KC" get "group-by-path/\$1" -r "\$realm" --fields id --format csv --noquotes | tail -n1
}

# kc_create_new PATH JSON: create that leaves an existing object (409) as it is.
kc_create_new() {
  local out
  out="\$("\$KC" create "\$1" -r "\$realm" -f - <<<"\$2" 2>&1)" || grep -qiE '409|conflict|already exists' <<<"\$out" || { echo "\$out" >&2; exit 1; }
}

# The KMS roles and their attributes come from the realm file; only envector's own are made here if missing.
for role in security ops app; do
  ensure_realm_role "\$role"
done

# No person holds realm-admin: with it, an account could give itself a KMS role or rewrite one around KMS
# (the KMS role model). The security account manages the members of /envector-users and gives them envector's roles,
# nothing else (the realm file also gives /envector-security query-users, which lists only the users it may see). The
# admin-permissions client takes no import, so the permissions are made here.
az="clients/\$("\$KC" get clients -r "\$realm" -q clientId=admin-permissions --fields id --format csv --noquotes | head -n1)/authz/resource-server"
role_ids=""
for role in security ops app; do
  role_ids+="\${role_ids:+,}\"\$("\$KC" get "roles/\$role" -r "\$realm" --fields id --format csv --noquotes | tail -n1)\""
done
kc_create_new "\$az/policy/group" "{\"name\":\"envector-user-managers\",\"groups\":[{\"id\":\"\$(group_id envector-security)\",\"extendChildren\":false}]}"
kc_create_new "\$az/permission/scope" "{\"name\":\"envector-users\",\"resourceType\":\"Groups\",\"scopes\":[\"view\",\"view-members\",\"manage-members\",\"manage-membership\",\"manage-membership-of-members\"],\"resources\":[\"\$(group_id envector-users)\"],\"policies\":[\"envector-user-managers\"]}"
kc_create_new "\$az/permission/scope" "{\"name\":\"envector-roles\",\"resourceType\":\"Roles\",\"scopes\":[\"map-role\"],\"resources\":[\$role_ids],\"policies\":[\"envector-user-managers\"]}"
# Keycloak maps a role only with map-roles on the user as well; envector-roles keeps that to envector's three.
kc_create_new "\$az/permission/scope" "{\"name\":\"envector-role-mapping\",\"resourceType\":\"Users\",\"scopes\":[\"map-roles\"],\"policies\":[\"envector-user-managers\"]}"

# envector's own realm (without KMS; --kms takes the Admin API path).
# Every account is in a tenant (/tenants/<t>): the audit service reads only the token's tenant and refuses a token without one.
ensure_user security security@example.com Security Admin - security ""
ensure_user ops ops@example.com Ops Operator - ops ""
ensure_user app app@example.com App User - app ""
ensure_user app-a app-a@example.com App UserA - app ""
ensure_user app-b app-b@example.com App UserB - app "" tenant-b
ensure_user audit-only audit-only@example.com Audit Reader - audit-only ""
ensure_user audit-exporter audit-exporter@example.com Audit Exporter - audit-exporter ""
echo "Seeded Keycloak users in realm '\$realm' using bootstrap admin '${admin_user}'."
echo "envector user management: security (password: \$pw)"

# Keycloak's bootstrap admin is temporary; see the same step in the REST path below.
if [[ "${keep_bootstrap_admin}" != true ]]; then
  admin_json="\$("\$KC" get users -r master -q username="${admin_user}" -q exact=true -q briefRepresentation=false)"
  admin_id="\$(grep -o '"id" *: *"[^"]*"' <<<"\$admin_json" | head -n1 | sed 's/.*"\([^"]*\)"\$/\1/')"
  if [[ -n "\$admin_id" ]] && tr -d '[:space:]' <<<"\$admin_json" | grep -q '"is_temporary_admin":\["true"\]'; then
    "\$KC" delete "users/\$admin_id" -r master
    echo "Deleted the temporary bootstrap admin '${admin_user}'. To seed again, make one with: kc.sh bootstrap-admin user"
  else
    echo "Kept '${admin_user}': Keycloak does not mark it as a temporary admin."
  fi
fi
EOF
}

! "$key_deleter" || "$kms" || { echo "--key-deleter needs --kms: key-deleter is a KMS role" >&2; exit 1; }
# CI makes and drops keys on every run: there the app accounts always get key-deleter, so no run leaves keys behind.
if "$kms" && [[ "${GITHUB_ACTIONS:-}" == true ]]; then key_deleter=true; fi

# With KMS the realm is the KMS's: its seed makes he-kms from the KMS's default realm file, with its accounts, and
# adds envector-cli and its client scopes; the rest of envector's part is added below.
if "$kms"; then
  [[ -n "${HE_KMS_ROLES_CLIENT_SECRET:-}" ]] || { echo "--kms needs HE_KMS_ROLES_CLIENT_SECRET, the secret the KMS uses" >&2; exit 1; }
  [[ -n "$kms_address" && -f "$kms_cacert" ]] ||
    { echo "--kms needs the running KMS: --kms-address and --kms-cacert, or source .kms/<project>-kms.env.addresses" >&2; exit 1; }
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  : "${HE_KMS_COMPOSE_DIR:?Export HE_KMS_COMPOSE_DIR as the KMS docker-compose directory}"
  kms_seed="${HE_KMS_COMPOSE_DIR}/../scripts/auth/seed_local_keycloak_users.sh"
  [[ -f "$kms_seed" ]] || { echo "KMS seed script not found at $kms_seed" >&2; exit 1; }
  kms_profile="$(mktemp)"
  trap 'rm -f "$kms_profile"' EXIT
  json_kms_profile "${script_dir}/../../docker-compose/keycloak/import/envector-realm.json" >"$kms_profile"
  kms_seed_args=(--scheme "$scheme" --host "$host" --port "$port" --realm "$realm" --timeout "$timeout_seconds"
    --admin-user "$admin_user" --profile "$kms_profile" --keep-bootstrap-admin)
  [[ -z "$ca_cert" ]] || kms_seed_args+=(--cacert "$ca_cert")
  [[ -z "$resolve_value" ]] || kms_seed_args+=(--resolve "$resolve_value")
  ! "$insecure" || kms_seed_args+=(--insecure)
  printf '%s\n%s\n' "$admin_pass" "$user_password" | bash "$kms_seed" "${kms_seed_args[@]}"
fi

start_time=$(date +%s)
until curl "${curl_common[@]}" "$realm_ready_url" >/dev/null 2>&1; do
  now=$(date +%s)
  if (( now - start_time >= timeout_seconds )); then
    echo "Timed out waiting for Keycloak realm readiness: ${realm_ready_url}" >&2
    exit 1
  fi
  sleep 1
done

admin_token_response="$(
  curl "${curl_no_fail[@]}" \
    -X POST "$admin_token_url" \
    -H "content-type: application/x-www-form-urlencoded" \
    --data-urlencode "grant_type=password" \
    --data-urlencode "client_id=admin-cli" \
    --data-urlencode "username=${admin_user}" \
    --data-urlencode "password=${admin_pass}" || true
)"
admin_token="$(json_get_field "$admin_token_response" "access_token" 2>/dev/null || true)"

if [[ -z "$admin_token" ]]; then
  if json_error_description_equals "$admin_token_response" "HTTPS required" >/dev/null 2>&1; then
    seed_via_container_kcadm
    exit 0
  fi
  echo "Failed to acquire Keycloak admin token" >&2
  echo "An earlier seed deletes the temporary bootstrap admin; make one with: kc.sh bootstrap-admin user" >&2
  [[ -n "$admin_token_response" ]] && printf '%s\n' "$admin_token_response" >&2
  exit 1
fi

kc_get() {
  local path="$1"
  curl "${curl_common[@]}" -H "Authorization: Bearer ${admin_token}" "${admin_api}${path}"
}

kc_post() {
  local path="$1"
  local payload="$2"
  curl "${curl_common[@]}" -X POST \
    -H "Authorization: Bearer ${admin_token}" \
    -H "content-type: application/json" \
    -d "$payload" \
    "${admin_api}${path}" >/dev/null
}

kc_put() {
  local path="$1"
  local payload="$2"
  curl "${curl_common[@]}" -X PUT \
    -H "Authorization: Bearer ${admin_token}" \
    -H "content-type: application/json" \
    -d "$payload" \
    "${admin_api}${path}" >/dev/null
}

kc_delete_payload() {
  local path="$1"
  local payload="$2"
  curl "${curl_common[@]}" -X DELETE \
    -H "Authorization: Bearer ${admin_token}" \
    -H "content-type: application/json" \
    -d "$payload" \
    "${admin_api}${path}" >/dev/null
}

kc_delete() {
  local path="$1"
  curl "${curl_common[@]}" -X DELETE \
    -H "Authorization: Bearer ${admin_token}" \
    "${admin_api}${path}" >/dev/null
}

# kc_post_new PATH PAYLOAD: POST that leaves an existing object (409) as it is.
kc_post_new() {
  local code
  code="$(curl "${curl_no_fail[@]}" -o /dev/null -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${admin_token}" -H "content-type: application/json" -d "$2" "${admin_api}$1")"
  [[ "$code" == 2?? || "$code" == 409 ]] || { echo "POST $1 failed: HTTP ${code}" >&2; exit 1; }
}

ensure_client_id() {
  local client_name="$1"
  local client_id

  client_id="$(json_first_array_field "$(kc_get "/clients?clientId=${client_name}")" "id")"
  if [[ -z "$client_id" ]]; then
    echo "Failed to find Keycloak client: ${client_name}" >&2
    exit 1
  fi

  printf '%s\n' "$client_id"
}

ensure_realm_role() {
  local role_name="$1"
  local role_payload

  role_payload="$(json_find_named_object "$(kc_get "/roles")" "$role_name")"
  if [[ -n "$role_payload" ]]; then
    printf '%s\n' "$role_payload"
    return
  fi

  kc_post "/roles" "$(json_make_name_object "$role_name")"
  role_payload="$(json_find_named_object "$(kc_get "/roles")" "$role_name")"
  if [[ -z "$role_payload" ]]; then
    echo "Failed to create Keycloak realm role: ${role_name}" >&2
    exit 1
  fi

  printf '%s\n' "$role_payload"
}

sync_envector_roles() {
  local user_id="$1"
  local desired_roles_csv="$2"

  local current_roles_json
  current_roles_json="$(kc_get "/users/${user_id}/role-mappings/realm")"

  local desired_roles_json
  desired_roles_json="$(json_csv_to_array "$desired_roles_csv")"

  local role_name
  for role_name in security ops app; do
    local role_payload
    role_payload="$(ensure_realm_role "$role_name")"
    if json_object_array_contains_name "$current_roles_json" "$role_name"; then
      if ! json_string_array_contains "$desired_roles_json" "$role_name"; then
        kc_delete_payload "/users/${user_id}/role-mappings/realm" "$(json_wrap_array "$role_payload")"
      fi
    fi
  done

  current_roles_json="$(kc_get "/users/${user_id}/role-mappings/realm")"
  while IFS= read -r role_name; do
    [[ -n "$role_name" ]] || continue
    if ! json_object_array_contains_name "$current_roles_json" "$role_name"; then
      kc_post "/users/${user_id}/role-mappings/realm" "$(json_wrap_array "$(ensure_realm_role "$role_name")")"
    fi
  done < <(json_string_array_lines "$desired_roles_json")
}

# sync_kms_roles USER CSV: the user's he-kms client roles become CSV.
sync_kms_roles() {
  local user_id="$1" desired_json rc current role_name
  desired_json="$(json_csv_to_array "$2")"
  rc="$(ensure_client_id he-kms)"
  current="$(kc_get "/users/${user_id}/role-mappings/clients/${rc}")"
  while IFS= read -r role_name; do
    [[ -n "$role_name" ]] || continue
    json_string_array_contains "$desired_json" "$role_name" ||
      kc_delete_payload "/users/${user_id}/role-mappings/clients/${rc}" "$(json_wrap_array "$(kc_get "/clients/${rc}/roles/${role_name}")")"
  done < <(json_role_names "$current")
  while IFS= read -r role_name; do
    [[ -n "$role_name" ]] || continue
    json_object_array_contains_name "$current" "$role_name" ||
      kc_post "/users/${user_id}/role-mappings/clients/${rc}" "$(json_wrap_array "$(kc_get "/clients/${rc}/roles/${role_name}")")"
  done < <(json_string_array_lines "$desired_json")
}

# ensure_user USERNAME EMAIL FIRST LAST PRINCIPAL ENVECTOR_ROLES KMS_ROLES [TENANT]: envector's roles are realm roles,
# the KMS roles client roles of he-kms (the KMS role model).
ensure_user() {
  local username="$1"
  local email="$2"
  local first_name="$3"
  local last_name="$4"
  local principal_id="$5"
  local desired_roles_csv="$6"
  local kms_roles_csv="$7"
  local user_tenant_id="${8:-$tenant_id}"

  local user_id
  user_id="$(json_first_array_field "$(kc_get "/users?username=${username}&exact=true")" "id")"

  local payload
  payload="$(json_make_user_payload "$username" "$email" "$first_name" "$last_name")"

  if [[ -z "$user_id" ]]; then
    kc_post "/users" "$payload"
    user_id="$(json_first_array_field "$(kc_get "/users?username=${username}&exact=true")" "id")"
  else
    kc_put "/users/${user_id}" "$payload"
  fi

  if [[ -z "$user_id" ]]; then
    echo "Failed to create or update Keycloak user: ${username}" >&2
    exit 1
  fi

  kc_put "/users/${user_id}/reset-password" "$(json_make_password_payload "$user_password")"
  sync_envector_roles "$user_id" "$desired_roles_csv"
  ! "$kms" || sync_kms_roles "$user_id" "$kms_roles_csv"
  # The tenant is the group /tenants/<t>: its tenant_id attribute becomes the token's tenant_id claim (the KMS role model).
  # "-" is a global account (system-admin, security), which carries no tenant_id.
  if [[ "$user_tenant_id" != - ]]; then
    kc_put "/users/${user_id}/groups/$(ensure_tenant_group "$user_tenant_id")" "{}"
  else
    # A global KMS account is also in its role's group (/system-admin, /security, /system-auditor), which KMS checks.
    local role gid
    IFS=, read -ra roles <<<"$kms_roles_csv"
    for role in ${roles[@]+"${roles[@]}"}; do
      gid="$(json_get_field "$(kc_get "/group-by-path/${role}" 2>/dev/null || true)" "id" 2>/dev/null || true)"
      [[ -z "$gid" ]] || kc_put "/users/${user_id}/groups/${gid}" "{}"
    done
  fi
  # An envector-only account (no KMS role) is in /envector-users, whose members the security account manages.
  if [[ -z "$kms_roles_csv" && -n "$desired_roles_csv" ]]; then
    kc_put "/users/${user_id}/groups/$(json_get_field "$(kc_get "/group-by-path/envector-users")" "id")" "{}"
  fi
  # envector's admin group, through which Keycloak lets the security account manage envector's users. It is not
  # KMS's /security, whose members a KMS system-admin chooses.
  if [[ ",${desired_roles_csv}," == *,security,* ]]; then
    kc_put "/users/${user_id}/groups/$(json_get_field "$(kc_get "/group-by-path/envector-security")" "id")" "{}"
  fi

  printf '%s\n' "$user_id"
}

# ensure_kms_rekeyer: the tenant role rekeyer, key.rekey alone, so the seeded app accounts can rekey without
# tenant-manager. Roles are added through the KMS role API with the security account, which checks the caller holds
# every capability it puts in and records the change (the KMS role model §4).
ensure_kms_rekeyer() {
  local token code
  token="$(json_get_field "$(curl "${curl_common[@]}" -X POST "${base_url}/realms/${realm}/protocol/openid-connect/token" \
    --data-urlencode grant_type=password --data-urlencode client_id=envector-cli \
    --data-urlencode username=security --data-urlencode "password=${user_password}")" access_token)"
  code="$(curl -sS -o /dev/null -w '%{http_code}' --cacert "$kms_cacert" -X PUT "https://${kms_address}/api/admin/roles/rekeyer" \
    -H "Authorization: Bearer ${token}" -H "content-type: application/json" \
    -d '{"capabilities":["key.rekey"],"grants":[],"global":false}')" || code=000
  [[ "$code" == 200 ]] || { echo "The KMS refused the role rekeyer (HTTP ${code}) at https://${kms_address}" >&2; exit 1; }
}

# wait_kms_key_deleter: the role API answers 200 even when the KMS failed to read the roles again, so the seed asks the
# KMS for the app account's capabilities until key.delete shows, and fails if it does not within the timeout. A token
# carrying a role the KMS does not know makes it read the roles again, at most every 30s.
wait_kms_key_deleter() {
  local token caps deadline=$((SECONDS + timeout_seconds + 30))
  while :; do
    token="$(json_get_field "$(curl "${curl_common[@]}" -X POST "${base_url}/realms/${realm}/protocol/openid-connect/token" \
      --data-urlencode grant_type=password --data-urlencode client_id=envector-cli \
      --data-urlencode username=app --data-urlencode "password=${user_password}")" access_token)"
    caps="$(curl -sS --cacert "$kms_cacert" "https://${kms_address}/api/auth/capabilities" -H "Authorization: Bearer ${token}" || true)"
    [[ "$caps" != *'"key.delete"'* ]] || return 0
    (( SECONDS < deadline )) || { echo "The KMS at https://${kms_address} does not give app key.delete: it has not read key-deleter" >&2; exit 1; }
    sleep 5
  done
}

# ensure_kms_key_deleter: the tenant role key-deleter, key.delete alone, so the seeded app accounts can delete the keys
# their tests make. No default role holds key.delete and the KMS role API cannot add it (the caller must hold it), so
# the bootstrap admin makes it in Keycloak, as the KMS role model says for a key-deletion role.
ensure_kms_key_deleter() {
  local client role='{"name":"key-deleter","description":"Deletes the tenant keys (development and test seed accounts only)","attributes":{"account_type":["tenant"],"capabilities":["key.delete"]}}'
  client="$(ensure_client_id he-kms)"
  kc_post_new "/clients/${client}/roles" "$role"
  kc_put "/clients/${client}/roles/key-deleter" "$role"
}

ensure_tenant_group() {
  local t="$1" gid
  gid="$(json_get_field "$(kc_get "/group-by-path/tenants/${t}" 2>/dev/null || true)" "id" 2>/dev/null || true)"
  if [[ -z "$gid" ]]; then
    kc_post "/groups/$(json_get_field "$(kc_get "/group-by-path/tenants")" "id")/children" "{\"name\":\"${t}\",\"attributes\":{\"tenant_id\":[\"${t}\"]}}"
    gid="$(json_get_field "$(kc_get "/group-by-path/tenants/${t}")" "id")"
  fi
  printf '%s\n' "$gid"
}

# envector's roles and groups: in envector's realm file already, and added to the KMS's realm he-kms (--kms). The
# security account lists users (query-users of /envector-security); Keycloak shows it only those it may view.
ensure_realm_role security >/dev/null
ensure_realm_role ops >/dev/null
ensure_realm_role app >/dev/null
kc_post_new "/groups" '{"name":"envector-security"}'
kc_post_new "/groups" '{"name":"envector-users"}'
kc_post_new "/groups" '{"name":"tenants"}'
rm_id="$(ensure_client_id realm-management)"
kc_post "/groups/$(json_get_field "$(kc_get "/group-by-path/envector-security")" "id")/role-mappings/clients/${rm_id}" \
  "$(json_wrap_array "$(kc_get "/clients/${rm_id}/roles/query-users")")"

# No person holds realm-admin: with it, an account could give itself a KMS role or rewrite one around KMS
# (the KMS role model). The security account manages the members of /envector-users and gives them envector's roles,
# nothing else (the realm file also gives /envector-security query-users, which lists only the users it may see). The
# admin-permissions client takes no import, so the permissions are made here.
ensure_envector_user_permissions() {
  local az group_id users_id role_ids="" role
  az="/clients/$(ensure_client_id admin-permissions)/authz/resource-server"
  group_id="$(json_get_field "$(kc_get "/group-by-path/envector-security")" "id")"
  users_id="$(json_get_field "$(kc_get "/group-by-path/envector-users")" "id")"
  for role in security ops app; do
    role_ids+="${role_ids:+,}\"$(json_get_field "$(kc_get "/roles/${role}")" "id")\""
  done
  kc_post_new "${az}/policy/group" "{\"name\":\"envector-user-managers\",\"groups\":[{\"id\":\"${group_id}\",\"extendChildren\":false}]}"
  kc_post_new "${az}/permission/scope" "{\"name\":\"envector-users\",\"resourceType\":\"Groups\",\"scopes\":[\"view\",\"view-members\",\"manage-members\",\"manage-membership\",\"manage-membership-of-members\"],\"resources\":[\"${users_id}\"],\"policies\":[\"envector-user-managers\"]}"
  kc_post_new "${az}/permission/scope" "{\"name\":\"envector-roles\",\"resourceType\":\"Roles\",\"scopes\":[\"map-role\"],\"resources\":[${role_ids}],\"policies\":[\"envector-user-managers\"]}"
  # Keycloak maps a role only with map-roles on the user as well; envector-roles keeps that to envector's three.
  kc_post_new "${az}/permission/scope" "{\"name\":\"envector-role-mapping\",\"resourceType\":\"Users\",\"scopes\":[\"map-roles\"],\"policies\":[\"envector-user-managers\"]}"
}
ensure_envector_user_permissions

# The KMS's own accounts (system-admin, system-auditor, tenant-a-manager, tenant-a-user) come from the KMS seed.
if "$kms"; then
  ensure_user "security" "security@example.com" "Security" "Admin" "-" "security" "security" "-" >/dev/null
  app_kms_roles="key-operator,decryptor,rekeyer"
  if "$key_deleter"; then
    # Made in Keycloak before the role API call below, which makes the KMS read the roles again, so the KMS knows
    # key-deleter when the seed ends.
    ensure_kms_key_deleter
    app_kms_roles+=",key-deleter"
  fi
  ensure_kms_rekeyer
  ensure_user "ops" "ops@example.com" "Ops" "Operator" "-" "ops" "" "-" >/dev/null
  ensure_user "app" "app@example.com" "App" "User" "-" "app" "$app_kms_roles" >/dev/null
  ensure_user "app-a" "app-a@example.com" "App" "UserA" "-" "app" "$app_kms_roles" >/dev/null
  ensure_user "app-b" "app-b@example.com" "App" "UserB" "-" "app" "$app_kms_roles" "tenant-b" >/dev/null
  ! "$key_deleter" || wait_kms_key_deleter
else
  # Every account is in a tenant (/tenants/<t>): the audit service reads only the token's tenant and refuses a token without one.
  ensure_user "security" "security@example.com" "Security" "Admin" "-" "security" "" >/dev/null
  ensure_user "ops" "ops@example.com" "Ops" "Operator" "-" "ops" "" >/dev/null
  ensure_user "app" "app@example.com" "App" "User" "-" "app" "" >/dev/null
  ensure_user "app-a" "app-a@example.com" "App" "UserA" "-" "app" "" >/dev/null
  ensure_user "app-b" "app-b@example.com" "App" "UserB" "-" "app" "" "tenant-b" >/dev/null
  ensure_user "audit-only" "audit-only@example.com" "Audit" "Reader" "-" "audit-only" "" >/dev/null
  ensure_user "audit-exporter" "audit-exporter@example.com" "Audit" "Exporter" "-" "audit-exporter" "" >/dev/null
fi

echo "Seeded Keycloak users in realm '${realm}' using bootstrap admin '${admin_user}'."
echo "envector user management: security (password: ${user_password})"

# Keycloak's bootstrap admin is temporary: "the account should exist only for the duration necessary to perform
# operations needed to gain permanent and more secure admin access. After that, the account needs to be removed
# manually." (https://www.keycloak.org/server/bootstrap-admin-recovery). Only an account Keycloak marks temporary
# (is_temporary_admin) is deleted, never an admin the operator made and passed in --admin-user.
if ! "$keep_bootstrap_admin"; then
  master_users="$(curl "${curl_common[@]}" -H "Authorization: Bearer ${admin_token}" \
    "${base_url}/admin/realms/master/users?username=${admin_user}&exact=true&briefRepresentation=false")"
  admin_id="$(json_first_array_field "$master_users" "id")"
  if [[ -n "$admin_id" ]] && grep -q '"is_temporary_admin":\["true"\]' <<<"${master_users//[[:space:]]/}"; then
    curl "${curl_common[@]}" -X DELETE -H "Authorization: Bearer ${admin_token}" \
      "${base_url}/admin/realms/master/users/${admin_id}" >/dev/null
    echo "Deleted the temporary bootstrap admin '${admin_user}'. To seed again, make one with: kc.sh bootstrap-admin user"
  else
    echo "Kept '${admin_user}': Keycloak does not mark it as a temporary admin."
  fi
fi
