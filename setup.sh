#!/usr/bin/env bash
# One-command setup: kind cluster "demo" + ingress-nginx + image build/load + Helm release "demo".
# Safe to run repeatedly: every step either checks first or uses an idempotent command.
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER=demo
RELEASE=demo
NAMESPACE=demo
CTX="kind-${CLUSTER}"
IMAGE_REPO=demo-service
INGRESS_NGINX_VERSION="${INGRESS_NGINX_VERSION:-controller-v1.11.2}"
HTTP_PORT="${HTTP_PORT:-80}"
HTTPS_PORT="${HTTPS_PORT:-443}"
INGRESS_HOST=demo.local

log() { printf '\n==> %s\n' "$*"; }

for bin in docker kind kubectl helm curl; do
  command -v "$bin" >/dev/null 2>&1 || { echo "missing required tool: $bin" >&2; exit 1; }
done

log "kind cluster '${CLUSTER}'"
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "cluster exists, reusing it"
  kind export kubeconfig --name "$CLUSTER" >/dev/null
else
  kind create cluster --name "$CLUSTER" --wait 120s --config - <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    labels:
      ingress-ready: "true"
    extraPortMappings:
      - containerPort: 80
        hostPort: ${HTTP_PORT}
        protocol: TCP
      - containerPort: 443
        hostPort: ${HTTPS_PORT}
        protocol: TCP
EOF
fi

log "ingress-nginx (${INGRESS_NGINX_VERSION})"
kubectl --context "$CTX" apply -f \
  "https://raw.githubusercontent.com/kubernetes/ingress-nginx/${INGRESS_NGINX_VERSION}/deploy/static/provider/kind/deploy.yaml"
kubectl --context "$CTX" -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=180s

log "building image"
# Tag = hash of the service sources: unchanged code -> same tag (no rollout), changed code -> new tag.
IMAGE_TAG="${IMAGE_TAG:-$(find service -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-12)}"
IMAGE="${IMAGE_REPO}:${IMAGE_TAG}"
docker build --provenance=false -t "$IMAGE" service/

log "loading ${IMAGE} into kind"
kind load docker-image "$IMAGE" --name "$CLUSTER"

log "helm release '${RELEASE}' in namespace '${NAMESPACE}'"
# The ingress-nginx admission webhook can take a few seconds to serve after the controller is Ready.
for attempt in 1 2 3 4 5; do
  if helm --kube-context "$CTX" upgrade --install "$RELEASE" ./chart \
      --namespace "$NAMESPACE" --create-namespace \
      --set image.repository="$IMAGE_REPO" --set image.tag="$IMAGE_TAG" \
      --wait --timeout 180s; then
    break
  fi
  [ "$attempt" -eq 5 ] && { echo "helm install failed after $attempt attempts" >&2; exit 1; }
  echo "helm attempt $attempt failed, retrying in 10s..."
  sleep 10
done

log "smoke test through the ingress"
for _ in $(seq 1 30); do
  if body=$(curl -fsS -H "Host: ${INGRESS_HOST}" "http://localhost:${HTTP_PORT}/" 2>/dev/null); then
    echo "$body"
    log "done. Verify with: curl -H 'Host: ${INGRESS_HOST}' http://localhost:${HTTP_PORT}/"
    exit 0
  fi
  sleep 2
done
echo "service did not answer through the ingress on http://localhost:${HTTP_PORT}/" >&2
exit 1
