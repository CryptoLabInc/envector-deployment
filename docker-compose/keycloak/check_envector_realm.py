#!/usr/bin/env python3
"""Check import/envector-realm.json, envector's realm without KMS, for what keeps Keycloak administration out of
reach of people.

No group, user or role holds realm-management's admin roles; envector's admin group (/envector-security, not
KMS's /security) holds only query-users, and the seed delegates the rest of envector user management to it through
fine-grained permissions, which need adminPermissionsEnabled. No client has a service account or a literal secret. envector-cli carries kc-admin-api by
default, which Keycloak 26.8.2 requires on Admin API tokens. With KMS the realm is the KMS's, and the seed adds
envector's client, roles and groups from this file.
Usage: check_envector_realm.py [REALM_FILE]
"""
import json
import pathlib
import sys

REALM = pathlib.Path(__file__).resolve().parent / "import" / "envector-realm.json"
GROUPS = {"envector-security", "envector-users", "tenants"}


def check(realm: dict) -> list:
    errors = []

    def want(ok, msg):
        if not ok:
            errors.append(msg)

    want(realm.get("adminPermissionsEnabled") is True, "adminPermissionsEnabled must be true")

    def walk(groups, prefix=""):
        for g in groups:
            yield prefix + "/" + g["name"], g
            yield from walk(g.get("subGroups", []), prefix + "/" + g["name"])

    groups = dict(walk(realm.get("groups", [])))
    want(GROUPS <= {p.lstrip("/") for p in groups}, f"top-level groups must include {sorted(GROUPS)}")
    for path, g in groups.items():
        rm = set((g.get("clientRoles") or {}).get("realm-management", []))
        allowed = {"query-users"} if path == "/envector-security" else set()
        want(rm <= allowed, f"group {path} holds realm-management {sorted(rm - allowed)}")
        want(not g.get("realmRoles"), f"group {path} holds realm roles {g.get('realmRoles')}")

    for u in realm.get("users", []):
        rm = (u.get("clientRoles") or {}).get("realm-management", [])
        want(not rm, f"user {u.get('username')} holds realm-management {sorted(rm)}")

    clients = {c["clientId"]: c for c in realm.get("clients", [])}
    for cid, c in clients.items():
        want(not c.get("serviceAccountsEnabled"), f"client {cid} has a service account")
        want(not c.get("secret"), f"client {cid} has a secret")
    want("kc-admin-api" in clients.get("envector-cli", {}).get("defaultClientScopes", []),
         "envector-cli must carry kc-admin-api by default (Keycloak 26.8.2 Admin API audience)")

    roles = realm.get("roles", {})
    every = list(roles.get("realm") or []) + [r for rs in (roles.get("client") or {}).values() for r in rs]
    for r in every + [realm.get("defaultRole") or {}]:
        rm = set(((r.get("composites") or {}).get("client") or {}).get("realm-management", []))
        want(not rm, f"role {r.get('name')} contains realm-management {sorted(rm)}")
    return errors


def main() -> int:
    path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else REALM
    errors = check(json.loads(path.read_text()))
    for e in errors:
        print(f"{path.name}: {e}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
