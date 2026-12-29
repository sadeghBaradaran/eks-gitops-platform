#!/usr/bin/env bash
# End-to-end test of the GitOps flow on the current kind cluster.
# Expects Argo CD to be installed (make local-cluster local-argocd).
#
# REVISION is the Git revision Argo CD deploys. With "main" the root Application
# is used, exactly as in a real cluster. For any other revision the child
# Applications are applied directly, because the ones in Git track main.
set -Eeuo pipefail # -E: run the ERR trap for failures inside k() too

REVISION="${REVISION:-main}"
CLUSTER="${KIND_CLUSTER:-gitops-local}"
CONTEXT="kind-${CLUSTER}"
PORT=18080

cd "$(dirname "$0")/.."
k() { kubectl --context "$CONTEXT" "$@"; }

debug() {
  echo "--- e2e failed, cluster state:"
  k -n argocd get applications -o wide || true
  k -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}{": "}{.status.conditions}{"\n"}{end}' || true
  k -n argocd get application pulse -o jsonpath='{.status.operationState.phase}{": "}{.status.operationState.message}{"\n"}' || true
  k -n pulse get all || true
  k -n pulse get events --sort-by=.lastTimestamp | tail -20 || true
}
trap debug ERR

VERSION="$(awk '/^appVersion:/ {gsub(/"/, "", $2); print $2}' charts/pulse/Chart.yaml)"
IMAGE="ghcr.io/sadeghbaradaran/pulse:${VERSION}"

echo "==> Build ${IMAGE} from this checkout and load it into kind"
docker build -q --build-arg "VERSION=${VERSION}" -t "$IMAGE" app
kind load docker-image "$IMAGE" --name "$CLUSTER"

echo "==> Deploy revision ${REVISION} through Argo CD"
if [[ "$REVISION" == "main" ]]; then
  k apply -f gitops/root-local.yaml
else
  for app in gitops/clusters/dev/*.yaml; do
    sed "s|targetRevision: main|targetRevision: ${REVISION}|" "$app" | k apply -f -
  done
fi

echo "==> Wait for pulse to be synced and healthy"
k -n argocd wait --for=create application/pulse --timeout=120s
k -n argocd wait --for=jsonpath='{.status.sync.status}'=Synced application/pulse --timeout=300s
k -n argocd wait --for=jsonpath='{.status.health.status}'=Healthy application/pulse --timeout=300s

echo "==> The service answers with the expected version and environment"
k -n pulse port-forward svc/pulse "${PORT}:80" >/dev/null &
PF_PID=$!
trap 'kill "$PF_PID" 2>/dev/null || true' EXIT
BODY="$(curl -fsS --retry 10 --retry-delay 1 --retry-all-errors "http://localhost:${PORT}/")"
echo "$BODY"
grep -q "\"version\":\"${VERSION}\"" <<<"$BODY"
grep -q '"env":"dev"' <<<"$BODY"

echo "==> Argo CD reverts manual changes (selfHeal)"
# Change targetPort, not port: port is the merge key of the list, so re-applying
# the manifest would add a second "http" port instead of restoring the first.
k -n pulse patch service pulse --type=json \
  -p '[{"op": "replace", "path": "/spec/ports/0/targetPort", "value": 9999}]'
k -n pulse wait --for=jsonpath='{.spec.ports[0].targetPort}'=http service/pulse --timeout=180s

echo "==> e2e passed"
