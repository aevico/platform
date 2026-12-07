#!/usr/bin/env bash
# Apply the upstream Gateway API CRD bundle pinned in the platform values file.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
values="${root}/infra/helm/platform/values.yaml"

read -r version channel < <(python3 - "${values}" <<'PY'
import sys

section = None
version = None
channel = None
with open(sys.argv[1], encoding="utf-8") as handle:
    for raw in handle:
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        if not line.startswith((" ", "\t")):
            section = line.split(":", 1)[0]
            continue
        if section != "gatewayApi":
            continue
        key, _, value = line.strip().partition(":")
        value = value.strip().strip("'\"")
        if key == "version":
            version = value
        elif key == "channel":
            channel = value

if not version or not channel:
    raise SystemExit("gatewayApi.version and gatewayApi.channel are required in values.yaml")
print(version, channel)
PY
)

url="https://github.com/kubernetes-sigs/gateway-api/releases/download/${version}/${channel}-install.yaml"
echo "Applying Gateway API ${version} (${channel}) from ${url}"
kubectl apply --server-side -f "${url}"
