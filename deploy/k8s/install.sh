#!/bin/sh
# For a standalone cluster only (e.g. the local-rara rollback): on rara-linux, rararulab/gitops
# apps/kobo holds these secrets (SOPS) and infrastructure/cloudnative-pg the operator.
# Run on the node, once per cluster (and after rotating a credential): what Flux does not manage.
# Creates the secrets from the node's own credential files and installs the CloudNativePG
# operator. Everything else (Kobo, its database) comes from rararulab/kobo-gitops. Idempotent.
# Secrets never enter git.
#   ~/.config/kobo/gh.token      GitHub token (issue/CI sync, PRs, GHCR pull)
#   ~/.config/kobo/api.env       FACTORY_API_TOKEN
#   ~/.config/kobo/env           KOBO_TELEMETRY_URL / KOBO_TELEMETRY_TOKEN / KOBO_NODE_NAME
#   ~/.config/kobo/tunnel.token  Cloudflare Tunnel token
set -eu
C="$HOME/.config/kobo"
GH="$(cat "$C/gh.token")"
envfile="$(mktemp)"; trap 'rm -f "$envfile"' EXIT; chmod 600 "$envfile"
{
  echo "KOBO_REPO=https://github.com/rararulab/kobo.git"
  echo "GH_TOKEN=$GH"
  # `export KEY="value"` -> KEY=value (env files for kubectl must not carry shell quotes)
  sed -n "s/^export \([A-Z_]*\)=[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}\$/\1=\2/p" "$C/api.env" "$C/env"
} > "$envfile"
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata: { name: kobo }
YAML
kubectl -n kobo create secret generic kobo-env --from-env-file="$envfile" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kobo create secret generic kobo-tunnel --from-file=token="$C/tunnel.token" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kobo create secret docker-registry ghcr --docker-server=ghcr.io --docker-username=crrowbot \
  --docker-password="$GH" --dry-run=client -o yaml | kubectl apply -f -
# Flux reads rararulab/kobo-gitops and the registry with the same bot token.
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata: { name: flux-system }
YAML
kubectl -n flux-system create secret generic flux-system --from-literal=username=x-access-token \
  --from-literal=password="$GH" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n flux-system create secret docker-registry ghcr --docker-server=ghcr.io --docker-username=crrowbot \
  --docker-password="$GH" --dry-run=client -o yaml | kubectl apply -f -
# CloudNativePG operator (cluster-wide, idempotent).
CNPG_VERSION=1.30.2
kubectl apply --server-side -f "https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-${CNPG_VERSION%.*}/releases/cnpg-${CNPG_VERSION}.yaml" >/dev/null
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s
echo "secrets and operator ready; Flux bootstrap (standalone): see rararulab/kobo-gitops clusters/local-rara/AGENTS.md"
