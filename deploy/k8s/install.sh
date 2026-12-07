#!/bin/sh
# Run on the node. Creates the namespace secrets from the node's own credential files, then
# applies deploy/k8s/kobo.yaml. Idempotent. Secrets never enter git.
#   ~/.config/kobo/gh.token      GitHub token (issue/CI sync, PRs, GHCR pull)
#   ~/.config/kobo/api.env       FACTORY_API_TOKEN
#   ~/.config/kobo/env           KOBO_TELEMETRY_URL / KOBO_TELEMETRY_TOKEN / KOBO_NODE_NAME
#   ~/.config/kobo/tunnel.token  Cloudflare Tunnel token
set -eu
C="$HOME/.config/kobo"
HERE="$(cd "$(dirname "$0")" && pwd)"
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
# CloudNativePG operator (cluster-wide, idempotent), then Kobo's database before Kobo itself.
CNPG_VERSION=1.30.2
kubectl apply --server-side -f "https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-${CNPG_VERSION%.*}/releases/cnpg-${CNPG_VERSION}.yaml" >/dev/null
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s
kubectl apply -f "$HERE/postgres.yaml"
kubectl -n kobo wait --for=condition=Ready cluster/kobo-pg --timeout=600s
kubectl apply -f "$HERE/kobo.yaml"
