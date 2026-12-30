#!/usr/bin/env bash
# Pull the images Argo CD needs on every node of the kind cluster.
# Public registries sometimes answer "429 Too Many Requests" to shared CI runners.
# Retrying here takes minutes at worst; inside the cluster it fails the Helm install.
set -euo pipefail

: "${ARGOCD_CHART_VERSION:?set by the Makefile}"
CLUSTER="${KIND_CLUSTER:-gitops-local}"
ATTEMPTS=5
DELAY="${RETRY_DELAY:-15}" # seconds, doubled after each failed attempt

cd "$(dirname "$0")/.."

# The node pulls the image itself: "kind load" fails for multi-platform images.
pull() {
  local node="$1" image="$2" delay="$DELAY" attempt
  for ((attempt = 1; attempt <= ATTEMPTS; attempt++)); do
    docker exec "$node" crictl pull "$image" && return
    if ((attempt < ATTEMPTS)); then
      echo "Pull ${attempt}/${ATTEMPTS} of ${image} on ${node} failed, retrying in ${delay}s"
      sleep "$delay"
      delay=$((delay * 2))
    fi
  done
  echo "Could not pull ${image} on ${node} after ${ATTEMPTS} attempts" >&2
  return 1
}

# Read the images from the chart, so an upgrade needs no change here.
manifests="$(helm template argocd argo-cd --repo https://argoproj.github.io/argo-helm \
  --version "$ARGOCD_CHART_VERSION" -n argocd -f gitops/argocd/values.yaml)"
images="$(awk '$1 == "image:" {gsub(/"/, "", $2); print $2}' <<<"$manifests" | sort -u)"
[[ -n "$images" ]] || { echo "No images found in the Argo CD chart" >&2; exit 1; }

nodes="$(kind get nodes --name "$CLUSTER")"
[[ -n "$nodes" ]] || { echo "No nodes found in kind cluster ${CLUSTER}" >&2; exit 1; }

for image in $images; do
  for node in $nodes; do
    pull "$node" "$image"
  done
done
