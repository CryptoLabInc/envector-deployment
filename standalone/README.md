# enVector Standalone

Run enVector vector search on one host with SQLite and local object storage. Use the same image for a local evaluation and a shared environment authenticated by Keycloak.

Follow the [Standalone Quickstart](https://docs.envector.io/get-started/installation/standalone) for local and team setup.

This directory contains Compose files for local and team deployments, an optional Keycloak overlay and sample realm, and an `.env.example` configuration template. Use `keycloak-token.py` to get a Keycloak token and `verify_deployment.py` to check the deployment.

Compose defaults to `cryptolabinc/envector-standalone:latest` on Docker Hub. Only stable releases with both amd64 and arm64 images update `latest`. To match an SDK wheel, set `ENVECTOR_STANDALONE_IMAGE=cryptolabinc/envector-standalone:<release-tag>` in `.env`, replacing `<release-tag>` with the exact Git tag. Standalone starts without a license token.
