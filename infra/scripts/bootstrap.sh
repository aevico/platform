#!/usr/bin/env bash
# Bring up platform infrastructure, then the shared Gateway and portal dependencies.
# Usage: infra/scripts/bootstrap.sh [--kind]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
values="${root}/infra/helm/platform/values.yaml"
kind_config="${root}/infra/kind/cluster.yaml"
local_dir="${root}/infra/.local"
use_kind=false
if [[ "${1:-}" == "--kind" ]]; then
  use_kind=true
fi

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing required command: $1" >&2
    exit 1
  }
}

need kubectl
need helm
need python3

val() {
  python3 - "$values" "$1" <<'PY'
import sys, yaml
node = yaml.safe_load(open(sys.argv[1]))
for part in sys.argv[2].split("."):
    if not isinstance(node, dict) or part not in node:
        raise SystemExit(f"missing values key: {sys.argv[2]}")
    node = node[part]
if isinstance(node, bool):
    print("true" if node else "false")
else:
    print(node)
PY
}

ensure_cluster() {
  if kubectl get --raw=/readyz >/dev/null 2>&1; then
    return
  fi
  if [[ "$use_kind" != true ]]; then
    echo "The current kubectl context is not reachable. Start the cluster, or run: infra/scripts/bootstrap.sh --kind" >&2
    exit 1
  fi
  need kind
  need docker
  if kind get clusters | grep -qx platform-lab; then
    docker start platform-lab-control-plane
  else
    kind create cluster --config "$kind_config"
  fi
  kubectl config use-context kind-platform-lab
  for _ in $(seq 1 60); do
    kubectl get --raw=/readyz >/dev/null 2>&1 && return
    sleep 2
  done
  echo "kind cluster did not become ready" >&2
  exit 1
}

install_local_path() {
  [[ "$(val localPath.enabled)" == "true" ]] || return 0
  if kubectl get storageclass -o jsonpath='{range .items[*]}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\n"}{end}' | grep -qx true; then
    echo "Default StorageClass already present; leaving it in place"
    return 0
  fi
  kubectl apply -f "$(val localPath.manifest)"
  kubectl wait --namespace local-path-storage --for=condition=available deployment/local-path-provisioner --timeout=180s
  kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
}

apply_url() {
  echo "Applying $1"
  kubectl apply --server-side --force-conflicts -f "$1"
}

install_gateway_api() {
  local version channel
  version="$(val gatewayApi.version)"
  channel="$(val gatewayApi.channel)"
  apply_url "https://github.com/kubernetes-sigs/gateway-api/releases/download/${version}/${channel}-install.yaml"
}

install_inference_crds() {
  apply_url "$(val inferenceExtension.manifest)"
}

helm_from_section() {
  local section="$1"
  local tmp meta_file
  tmp="$(mktemp)"
  meta_file="$(mktemp)"
  python3 - "$values" "$section" "$tmp" "$meta_file" <<'PY'
import sys, yaml
vals = yaml.safe_load(open(sys.argv[1]))
node = vals
for part in sys.argv[2].split("."):
    node = node[part]
install = node["install"]
yaml.safe_dump(install.get("helmValues") or {}, open(sys.argv[3], "w"), sort_keys=False)
open(sys.argv[4], "w").write("\n".join([
    "true" if install.get("enabled", True) else "false",
    install.get("release", ""),
    install.get("namespace", ""),
    install.get("chart", ""),
    str(install.get("version", "")),
    install.get("repoName", ""),
    install.get("repoURL", ""),
    install.get("wait", ""),
]) + "\n")
PY
  local enabled release namespace chart version repo_name repo_url wait_for
  {
    read -r enabled
    read -r release
    read -r namespace
    read -r chart
    read -r version
    read -r repo_name
    read -r repo_url
    read -r wait_for
  } < "$meta_file"
  rm -f "$meta_file"
  if [[ "$enabled" != "true" ]]; then
    rm -f "$tmp"
    return 0
  fi
  if [[ -n "$repo_url" ]]; then
    helm repo add "$repo_name" "$repo_url"
    helm repo update "$repo_name"
  fi
  echo "Installing ${release} (${chart} ${version}) into ${namespace}"
  helm upgrade --install "$release" "$chart" \
    --version "$version" \
    --namespace "$namespace" \
    --create-namespace \
    --timeout 15m \
    -f "$tmp"
  rm -f "$tmp"
  if [[ -n "$wait_for" ]]; then
    if [[ "$wait_for" == deployment/* ]]; then
      kubectl rollout status "$wait_for" --namespace "$namespace" --timeout=600s
    else
      # shellcheck disable=SC2086
      kubectl wait --namespace "$namespace" --for=condition=ready $wait_for --timeout=600s
    fi
  fi
}

install_envoy() {
  local version namespace crds chart
  version="$(val envoyGateway.install.version)"
  namespace="$(val envoyGateway.install.namespace)"
  crds="$(val envoyGateway.install.crdsChart)"
  chart="$(val envoyGateway.install.chart)"
  if kubectl get deployment envoy-gateway -n "$namespace" >/dev/null 2>&1; then
    echo "Envoy Gateway controller is already installed in ${namespace}"
  else
  echo "Installing Envoy Gateway CRDs ${version}"
  helm template eg-crds "$crds" \
    --version "$version" \
    --set crds.gatewayAPI.enabled=false \
    --set crds.envoyGateway.enabled=true \
    | grep -v '^Pulled:' | grep -v '^Digest:' \
    | kubectl apply --server-side --force-conflicts -f -
  echo "Installing Envoy Gateway controller ${version}"
  helm upgrade --install envoy-gateway "$chart" \
    --version "$version" \
    --namespace "$namespace" \
    --create-namespace \
    --skip-crds \
    --timeout 15m
  kubectl wait --namespace "$namespace" --for=condition=available deployment/envoy-gateway --timeout=300s
  fi
  kubectl apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: envoy-gateway-inference-access
rules:
  - apiGroups: ["inference.networking.k8s.io"]
    resources: ["inferencepools", "inferenceobjectives"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: envoy-gateway-inference-access
subjects:
  - kind: ServiceAccount
    name: envoy-gateway
    namespace: envoy-gateway-system
roleRef:
  kind: ClusterRole
  name: envoy-gateway-inference-access
  apiGroup: rbac.authorization.k8s.io
EOF
}

ensure_secret() {
  local namespace="$1" name="$2"
  shift 2
  if kubectl get secret "$name" -n "$namespace" >/dev/null 2>&1; then
    return 0
  fi
  kubectl create secret generic "$name" -n "$namespace" "$@"
}

rand() {
  python3 - <<'PY'
import secrets
print(secrets.token_hex(16))
PY
}

create_secrets() {
  local ns pg redis kc_pass portal_pass master
  ns="$(val keycloak.namespace)"
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
  pg="$(rand)"
  redis="$(rand)"
  kc_pass="$(rand)"
  portal_pass="$(rand)"
  master="sk-aevico-$(rand)"
  ensure_secret "$ns" aevico-postgres --from-literal=postgres-password="$pg"
  ensure_secret "$ns" aevico-redis --from-literal=redis-password="$redis"
  ensure_secret "$ns" aevico-keycloak \
    --from-literal=username=admin \
    --from-literal=password="$kc_pass"
  ensure_secret "$ns" aevico-portal-user --from-literal=password="$portal_pass"
  ensure_secret "$ns" aevico-portal-oidc --from-literal=client-secret="$(rand)"
  pg="$(kubectl get secret aevico-postgres -n "$ns" -o jsonpath='{.data.postgres-password}' | base64 -d)"
  master="$(kubectl get secret aevico-litellm -n "$ns" -o jsonpath='{.data.master-key}' 2>/dev/null || true)"
  if [[ -z "$master" ]]; then
    master="sk-aevico-$(rand)"
  fi
  kubectl create secret generic aevico-litellm -n "$ns" \
    --from-literal=master-key="$master" \
    --from-literal=database-url="postgresql://postgres:${pg}@postgres:5432/litellm" \
    --dry-run=client -o yaml | kubectl apply -f -
  mkdir -p "$local_dir"
  chmod 700 "$local_dir"
  local creds="${local_dir}/credentials.txt"
  if [[ ! -f "$creds" ]]; then
    umask 077
    cat > "$creds" <<EOF
Keycloak admin: admin
Keycloak admin password: $(kubectl get secret aevico-keycloak -n "$ns" -o jsonpath='{.data.password}' | base64 -d)
Portal user: $(val keycloak.portalUser.email)
Portal password: $(kubectl get secret aevico-portal-user -n "$ns" -o jsonpath='{.data.password}' | base64 -d)
LiteLLM master key: $(kubectl get secret aevico-litellm -n "$ns" -o jsonpath='{.data.master-key}' | base64 -d)
EOF
  fi
}

configure_keycloak() {
  [[ "$(val keycloak.enabled)" == "true" ]] || return 0
  local ns pod realm admin_user admin_pass client_id portal_email portal_pass
  ns="$(val keycloak.namespace)"
  realm="$(val keycloak.realm)"
  client_id="$(val keycloak.portalClientId)"
  portal_email="$(val keycloak.portalUser.email)"
  kubectl rollout status "deployment/keycloak" -n "$ns" --timeout=600s
  pod="$(kubectl get pod -n "$ns" -l app.kubernetes.io/name=keycloak -o jsonpath='{.items[0].metadata.name}')"
  admin_user="$(kubectl get secret aevico-keycloak -n "$ns" -o jsonpath='{.data.username}' | base64 -d)"
  admin_pass="$(kubectl get secret aevico-keycloak -n "$ns" -o jsonpath='{.data.password}' | base64 -d)"
  portal_pass="$(kubectl get secret aevico-portal-user -n "$ns" -o jsonpath='{.data.password}' | base64 -d)"
  local public_url redirect
  public_url="$(val edge.publicHTTPURL)"
  redirect="${public_url}/*"
  kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh config credentials \
    --config /tmp/kcadm.config \
    --server http://127.0.0.1:8080/auth \
    --realm master \
    --user "$admin_user" \
    --password "$admin_pass"
  if ! kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh get "realms/${realm}" --config /tmp/kcadm.config >/dev/null 2>&1; then
    kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh create realms \
      --config /tmp/kcadm.config \
      -s realm="$realm" \
      -s enabled=true \
      -s registrationAllowed="$(val keycloak.registrationAllowed)" \
      -s loginWithEmailAllowed=true \
      -s duplicateEmailsAllowed=false
  fi
  if ! kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh get clients -r "$realm" -q clientId="$client_id" --config /tmp/kcadm.config --fields id | grep -q id; then
    kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh create clients -r "$realm" \
      --config /tmp/kcadm.config \
      -s clientId="$client_id" \
      -s protocol=openid-connect \
      -s publicClient=false \
      -s standardFlowEnabled=true \
      -s directAccessGrantsEnabled=true \
      -s "redirectUris=[\"${redirect}\"]" \
      -s "webOrigins=[\"${public_url}\"]" \
      -s 'attributes."post.logout.redirect.uris"=+'
  fi
  local client_uuid secret
  client_uuid="$(kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh get clients -r "$realm" -q clientId="$client_id" --config /tmp/kcadm.config --fields id --format csv --noquotes | tail -n 1)"
  secret="$(kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh get "clients/${client_uuid}/client-secret" -r "$realm" --config /tmp/kcadm.config --fields value --format csv --noquotes | tail -n 1)"
  kubectl create secret generic aevico-portal-oidc -n "$ns" \
    --from-literal=client-secret="$secret" \
    --dry-run=client -o yaml | kubectl apply -f -
  if ! kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh get users -r "$realm" -q email="$portal_email" --config /tmp/kcadm.config --fields id | grep -q id; then
    kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh create users -r "$realm" \
      --config /tmp/kcadm.config \
      -s username="$portal_email" \
      -s email="$portal_email" \
      -s enabled=true \
      -s emailVerified=true
    kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh set-password -r "$realm" \
      --config /tmp/kcadm.config \
      --username "$portal_email" \
      --new-password "$portal_pass"
  fi
  configure_idp google
  configure_idp microsoft
}

configure_idp() {
  local provider="$1"
  [[ "$(val "keycloak.identityProviders.${provider}.enabled")" == "true" ]] || return 0
  local ns realm secret_name id_key secret_key client_id client_secret pod
  ns="$(val keycloak.namespace)"
  realm="$(val keycloak.realm)"
  secret_name="$(val "keycloak.identityProviders.${provider}.existingSecret")"
  id_key="$(val "keycloak.identityProviders.${provider}.clientIdKey")"
  secret_key="$(val "keycloak.identityProviders.${provider}.clientSecretKey")"
  client_id="$(kubectl get secret "$secret_name" -n "$ns" -o jsonpath="{.data.${id_key}}" | base64 -d)"
  client_secret="$(kubectl get secret "$secret_name" -n "$ns" -o jsonpath="{.data.${secret_key}}" | base64 -d)"
  pod="$(kubectl get pod -n "$ns" -l app.kubernetes.io/name=keycloak -o jsonpath='{.items[0].metadata.name}')"
  if kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh get "identity-provider/instances/${provider}" -r "$realm" --config /tmp/kcadm.config >/dev/null 2>&1; then
    return 0
  fi
  kubectl exec -n "$ns" "$pod" -- /opt/keycloak/bin/kcadm.sh create identity-provider/instances -r "$realm" \
    --config /tmp/kcadm.config \
    -s alias="$provider" \
    -s providerId="$provider" \
    -s enabled=true \
    -s "config.clientId=${client_id}" \
    -s "config.clientSecret=${client_secret}" \
    -s "config.defaultScope=openid email profile" \
    -s trustEmail=true \
    -s config.syncMode=IMPORT
}

echo "Ensuring cluster"
ensure_cluster
echo "Installing Gateway API CRDs"
install_gateway_api
echo "Installing Gateway API Inference Extension CRDs"
install_inference_crds
echo "Installing local-path storage"
install_local_path
helm_from_section certManager
install_envoy
create_secrets
helm_from_section postgres
helm_from_section redis
helm_from_section nats
helm_from_section llmD
echo "Installing platform chart"
helm upgrade --install aevico "${root}/infra/helm/platform" \
  --namespace aevico \
  --create-namespace \
  --timeout 15m \
  -f "$values"
configure_keycloak

public_url="$(val edge.publicHTTPURL)"
cat <<EOF

Bootstrap finished.
Keycloak login: ${public_url}/auth
Credentials: ${local_dir}/credentials.txt

Envoy redirects the portal to Keycloak. Keycloak is where Google, Microsoft,
and email/password login are configured. Set keycloak.identityProviders.google.enabled
and microsoft.enabled after creating those OAuth client secrets.

Frontend and api-service are not deployed. Their images are empty.
Set services.frontend and services.api-service, enable their httpRoutes, and set
auth.oidc.enabled once the portal image exists.
EOF
