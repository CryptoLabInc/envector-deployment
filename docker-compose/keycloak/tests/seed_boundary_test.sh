#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
image="quay.io/keycloak/keycloak:26.8.2"
name="envector-seed-boundary-$$"
password="boundary-test"

import="$(mktemp -d)"
cleanup() { docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$import"; }
trap cleanup EXIT

docker create --name "$name" -p 127.0.0.1::8080 \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=kcadmin -e KC_BOOTSTRAP_ADMIN_PASSWORD=kcadmin \
  "$image" start-dev --import-realm >/dev/null
cp "${root}/docker-compose/keycloak/import/envector-realm.json" "$import/"
chmod -R a+rX "$import"
docker cp "$import" "${name}:/opt/keycloak/data/import"
docker start "$name" >/dev/null
port="$(docker port "$name" 8080/tcp | head -n1 | sed 's/.*://')"
base="http://127.0.0.1:${port}"
api="${base}/admin/realms/envector"

ready=false
for _ in $(seq 1 90); do
  curl -sf "${base}/realms/envector/.well-known/openid-configuration" >/dev/null && { ready=true; break; }
  sleep 2
done
"$ready" || { docker logs --tail 30 "$name" >&2; echo "Keycloak did not serve the realm envector" >&2; exit 1; }

bash "${root}/scripts/auth/seed_local_keycloak_users.sh" --host 127.0.0.1 --port "$port" \
  --user-password "$password" --keep-bootstrap-admin >/dev/null

field() { python3 -I -c 'import json,sys; v=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
token() {
  curl -sf -X POST "${base}/realms/$1/protocol/openid-connect/token" -d grant_type=password -d "client_id=$2" \
    --data-urlencode "username=$3" --data-urlencode "password=$4" | field 'v["access_token"]'
}
admin="$(token master admin-cli kcadmin kcadmin)"
security="$(token envector envector-cli security "$password")"

call() {
  curl -s -o /dev/null -w '%{http_code}' -X "$2" -H "Authorization: Bearer $1" -H 'content-type: application/json' \
    "${api}$3" ${4:+-d "$4"}
}
as_admin() { curl -sf -H "Authorization: Bearer ${admin}" "${api}$1"; }
user_id() { as_admin "/users?username=$1&exact=true" | field 'v[0]["id"]'; }
role() { as_admin "/roles/$1"; }

call "$admin" POST /users '{"username":"outsider","enabled":true}' >/dev/null
outsider="$(user_id outsider)"
member="$(user_id ops)"

failures=0
expect() {
  local want="$1" got="$2" what="$3"
  if [[ "$got" == "$want" ]]; then
    echo "ok   ${got} ${what}"
  else
    echo "FAIL ${got} (want ${want}) ${what}"
    failures=$((failures + 1))
  fi
}

group="$(as_admin /group-by-path/envector-security | field 'v["id"]')"
rm_client="$(as_admin '/clients?clientId=realm-management' | field 'v[0]["id"]')"
expect "query-users" "$(as_admin "/groups/${group}/role-mappings/clients/${rm_client}" | field '",".join(sorted(r["name"] for r in v))')" \
  "/envector-security holds only query-users"

listed="$(curl -sf -H "Authorization: Bearer ${security}" "${api}/users?max=100" | field '",".join(sorted(u["username"] for u in v))')"
expect "" "$(tr , '\n' <<<"$listed" | grep -x outsider || true)" "the user list leaves out accounts outside /envector-users"
expect 201 "$(call "$security" POST /users '{"username":"made-by-security","enabled":true,"groups":["/envector-users"]}')" \
  "create a user in /envector-users"
made="$(user_id made-by-security)"
expect 204 "$(call "$security" PUT "/users/${made}/reset-password" '{"type":"password","value":"x-Password-1","temporary":false}')" \
  "set a member's password"
expect 204 "$(call "$security" POST "/users/${made}/role-mappings/realm" "[$(role app)]")" "give a member envector's role app"
expect 204 "$(call "$security" DELETE "/users/${made}" )" "delete a member"
# Keycloak has no per-group map-roles: envector's three roles can be put on any account (the guides say so).
expect 204 "$(call "$security" POST "/users/${outsider}/role-mappings/realm" "[$(role ops)]")" \
  "give an account outside /envector-users envector's role ops"

scopes="$(curl -sf -X POST "${base}/realms/envector/protocol/openid-connect/token" -d grant_type=password -d client_id=envector-cli \
  -d username=security --data-urlencode "password=${password}" -d 'scope=openid audit:read audit:export' | field 'v["scope"]')"
expect "audit:export audit:read" "$(tr ' ' '\n' <<<"$scopes" | grep '^audit:' | sort | xargs)" "security's token carries audit:read and audit:export"

expect 403 "$(call "$security" POST /users '{"username":"no-group","enabled":true}')" "create a user outside /envector-users"
expect 403 "$(call "$security" PUT "/users/${outsider}/reset-password" '{"type":"password","value":"x-Password-1","temporary":false}')" \
  "set the password of an account outside /envector-users"
expect 403 "$(call "$security" PUT "/users/${outsider}" '{"enabled":false}')" "disable an account outside /envector-users"
expect 403 "$(call "$security" DELETE "/users/${outsider}")" "delete an account outside /envector-users"
expect 403 "$(call "$security" POST "/users/${member}/role-mappings/realm" "[$(role audit-only)]")" "give a role other than envector's three"
expect 403 "$(call "$security" PUT "/users/${member}/groups/${group}")" "put a member in /envector-security"
expect 403 "$(call "$security" POST /roles '{"name":"made-by-security"}')" "create a realm role"
expect 403 "$(call "$security" PUT "/roles/app" '{"name":"app","attributes":{"x":["y"]}}')" "change a realm role"
expect 403 "$(call "$security" PUT "" '{"enabled":true}')" "change the realm settings"
expect 403 "$(call "$security" DELETE /admin-events)" "delete the admin events"
expect 403 "$(call "$security" POST "/users/${member}/impersonation")" "impersonate a member"
expect 403 "$(call "$security" GET "/clients/${rm_client}/client-secret")" "read a client secret"

[[ "$failures" == 0 ]] || { echo "${failures} boundary check(s) failed" >&2; exit 1; }
echo "seed permission boundary: all checks passed"
