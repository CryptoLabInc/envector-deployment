# enVector Standalone

Run encrypted vector search on one host with SQLite and local object storage. Local permits unauthenticated access on a trusted host. Team requires Keycloak tokens and supports separate writer and reader roles. Both use the same image and bind to loopback. They use separate volumes, and switching does not migrate indexes. [Stop the running configuration](#stop) before switching.

This directory contains Compose files for local and team deployments, an optional Keycloak overlay and sample realm, and an `.env.example` configuration template. Use `keycloak-token.py` to get a Keycloak token and `verify_deployment.py` to check the deployment.

## Prepare

Install Docker with Compose v2 and Python 3.12. Run these commands from this directory once the Standalone image and Python SDK for 1.6.6 are both published. The template uses `latest`. If you already have an `.env` file, keep it and check `ENVECTOR_STANDALONE_IMAGE`. Standalone starts without a license token.

For reproducible deployments, pin the image and SDK to the same release, for example `cryptolabinc/envector-standalone:1.6.6` and `pyenvector==1.6.6`.

```bash
test -e .env || cp .env.example .env
chmod 600 .env
docker pull cryptolabinc/envector-standalone:latest
python3.12 -m venv .venv
source .venv/bin/activate
python -m pip install pyenvector
```

## Local evaluation

```bash
docker compose -f compose.local.yaml up -d --wait
ENVECTOR_ADDRESS="$(docker compose -f compose.local.yaml port standalone 50050)" \
  python verify_deployment.py local
```

The check inserts sample vectors and expects **Water leak coverage** as the first result. The sample keys are stored in `.envector-demo-keys/`. Local listens on `127.0.0.1:50050` by default. Set `ENVECTOR_STANDALONE_PORT` in `.env` if needed and keep the listener on loopback.

## Team evaluation

The bundled Keycloak overlay uses `start-dev` for local evaluation. It listens on `127.0.0.1:8082` and Standalone listens on `127.0.0.1:50050`. Set a unique private `KEYCLOAK_ADMIN_PASSWORD` in `.env`, then set these values in the same file.

```dotenv
KEYCLOAK_ISSUER=http://localhost:8082/realms/envector
KEYCLOAK_JWKS_URL=http://keycloak:8080/realms/envector/protocol/openid-connect/certs
ENVECTOR_AUDIENCE=envector-api
```

```bash
docker compose -f compose.team.yaml -f compose.keycloak.yaml up -d --wait
```

Once Keycloak is ready, open `http://localhost:8082` on the host and sign in to the administration console with the admin credentials in `.env`. The imported `envector` realm has no users. Its three roles have the following permissions under the default Standalone policy.

| Realm role | Permissions |
| --- | --- |
| `app` | Read and write, including search and insert. |
| `ops` | Read only, including search. |
| `security` | Read and write with permission to bypass ownership checks. This evaluation does not require it. |

Create `demo-writer` and `demo-reader` in that realm, complete their required profile fields, and set non-temporary passwords. Assign the `app` realm role to `demo-writer` and the `ops` realm role to `demo-reader`.

The helper prompts for each password. Store tokens and the key bundle in a private directory, and rerun the helper when tokens expire.

```bash
mkdir -p "$HOME/.envector-demo/keys"
chmod 700 "$HOME/.envector-demo" "$HOME/.envector-demo/keys"
python keycloak-token.py demo-writer "$HOME/.envector-demo/app.token"
python keycloak-token.py demo-reader "$HOME/.envector-demo/ops.token"
export ENVECTOR_ADDRESS=127.0.0.1:50050
export ENVECTOR_KEY_PATH="$HOME/.envector-demo/keys"
unset ENVECTOR_KMS_ADDRESS
python verify_deployment.py verify-unauthenticated
ENVECTOR_ACCESS_TOKEN_FILE="$HOME/.envector-demo/app.token" python verify_deployment.py seed
ENVECTOR_ACCESS_TOKEN_FILE="$HOME/.envector-demo/ops.token" python verify_deployment.py verify-readonly
```

Without a token, expect `AuthenticationError` (or gRPC `UNAUTHENTICATED`). The writer seeds the sample index. The reader should see **Water leak coverage** first and receive `PermissionDenied` (or gRPC `PERMISSION_DENIED`) on a write.

`seed` can generate a bundle in an empty directory only if the server has not yet registered `ENVECTOR_DEMO_KEY_ID`, which defaults to `standalone_demo_key`. Every other client needs a copy of the original bundle under `ENVECTOR_KEY_PATH/ENVECTOR_DEMO_KEY_ID`. Use the same key ID for `seed`, `search`, and `verify-readonly`. Your team is responsible for protecting these keys.

To use a provisioned CryptoLab KMS, set `ENVECTOR_KMS_ADDRESS`. KMS takes precedence over `ENVECTOR_KEY_PATH` and requires TLS for remote addresses. Set `ENVECTOR_KMS_ACCESS_TOKEN_FILE` if your KMS requires a token, and `ENVECTOR_KMS_CA_FILE` if it requires a private CA. For a remote Standalone address, set `ENVECTOR_TLS=true` and use a TLS ingress.

For an existing Keycloak realm, configure the issuer, audience, and optional JWKS URL in `.env`. Tokens need a top-level `roles` claim and a principal claim, `sub` by default. Start Team with `docker compose -f compose.team.yaml up -d --wait` and obtain writer and reader tokens through your sign-in flow. See the [Standalone Quickstart](https://docs.envector.io/get-started/installation/standalone) for more details.

## Stop

Use the same Compose files used to start the deployment.

```bash
docker compose -f compose.local.yaml down
# Or, for the bundled Team evaluation
docker compose -f compose.team.yaml -f compose.keycloak.yaml down
```

For Team with an existing realm, run `docker compose -f compose.team.yaml down`. Named volumes persist. Keep the sample key bundle to reuse its index.
