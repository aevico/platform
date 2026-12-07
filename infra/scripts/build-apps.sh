#!/usr/bin/env bash
# Build the portal and api-service from the polyfeed submodule.
# Usage: infra/scripts/build-apps.sh
# Images: aevico/frontend:local and aevico/api-service:local.
# Loads them into kind cluster platform-lab when that cluster is running.
# Does not enable the Helm routes. Turn services.*.enabled and the matching
# httpRoutes on after the pods stay up.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"

if [[ ! -f polyfeed/Dockerfile.aevico || ! -f polyfeed/Dockerfile ]]; then
  echo "polyfeed submodule is missing. Run: git submodule update --init polyfeed" >&2
  exit 1
fi

frontend_image="${FRONTEND_IMAGE:-aevico/frontend:local}"
api_image="${API_IMAGE:-aevico/api-service:local}"
public_api_url="${NEXT_PUBLIC_POLYFEED_API_URL:-http://localhost:8080}"

docker build \
  -f polyfeed/Dockerfile.aevico \
  -t "$frontend_image" \
  --build-arg "NEXT_PUBLIC_POLYFEED_API_URL=${public_api_url}" \
  --build-arg "NEXT_PUBLIC_BACKEND_URL=${public_api_url}" \
  polyfeed

docker build \
  -f polyfeed/Dockerfile \
  --target api \
  -t "$api_image" \
  polyfeed

fetcher_image="${FETCHER_IMAGE:-aevico/fetcher:local}"
translator_image="${TRANSLATOR_IMAGE:-aevico/translator:local}"
outbox_image="${OUTBOX_IMAGE:-aevico/outbox-worker:local}"
operator_image="${OPERATOR_IMAGE:-aevico/tenant-operator:local}"
automation_image="${AUTOMATION_IMAGE:-aevico/automation-worker:local}"

docker build -f polyfeed/Dockerfile --target fetcher -t "$fetcher_image" polyfeed
docker build -f polyfeed/Dockerfile --target translator-worker -t "$translator_image" polyfeed
docker build -f polyfeed/Dockerfile --target outbox-worker -t "$outbox_image" polyfeed
docker build -f polyfeed/Dockerfile --target automation-worker -t "$automation_image" polyfeed
docker build -f polyfeed/Dockerfile --target tenant-operator -t "$operator_image" polyfeed

if command -v kind >/dev/null 2>&1 && kind get clusters 2>/dev/null | grep -qx platform-lab; then
  kind load docker-image "$frontend_image" --name platform-lab
  kind load docker-image "$api_image" --name platform-lab
  kind load docker-image "$fetcher_image" --name platform-lab
  kind load docker-image "$translator_image" --name platform-lab
  kind load docker-image "$outbox_image" --name platform-lab
  kind load docker-image "$operator_image" --name platform-lab
  kind load docker-image "$automation_image" --name platform-lab
  echo "loaded app images into kind cluster platform-lab"
else
  echo "kind cluster platform-lab is not running; images were built locally only"
fi
