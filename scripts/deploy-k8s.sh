#!/usr/bin/env bash
set -Eeuo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_root"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

for command_name in docker trivy kubectl k3s sudo; do
    command -v "$command_name" >/dev/null 2>&1 ||
        die "$command_name is required on this server."
done

docker info >/dev/null 2>&1 || die "Docker is unavailable or your user lacks permission."
kubectl get nodes >/dev/null 2>&1 || die "kubectl cannot access the Kubernetes cluster."

kubectl apply -f k8s/namespace.yaml

# Vérifie que le Secret existe ET contient les 3 clés requises
secret_keys="$(kubectl -n ticketing get secret ticketing-api-secrets -o jsonpath='{.data}' 2>/dev/null || true)"
[[ -n "$secret_keys" ]] || die "Create the ticketing-api-secrets Secret in namespace ticketing first."
for key in SECRET_KEY ADMIN_EMAIL ADMIN_PASSWORD; do
    grep -q "\"$key\"" <<< "$secret_keys" ||
        die "Secret ticketing-api-secrets is missing required key: $key"
done

printf 'Scanning Dockerfile and Kubernetes manifests with Trivy\n'
trivy config --severity CRITICAL,HIGH --exit-code 1 Dockerfile k8s/

image_tag="$(date -u +%Y%m%d%H%M%S)"
image="docker.io/library/ticketing-api:${image_tag}"
temporary_directory="$(mktemp -d)"
trap 'rm -rf "$temporary_directory"' EXIT

printf 'Building %s (no-cache for latest OS security patches)\n' "$image"
docker build --no-cache --pull --tag "$image" .

printf 'Running application tests\n'
docker run --rm -e SECRET_KEY=test-only-not-a-real-secret "$image" \
    python -m pytest app/tests -p no:cacheprovider

printf 'Scanning %s with Trivy\n' "$image"
trivy image \
    --scanners vuln \
    --ignore-unfixed \
    --severity CRITICAL,HIGH \
    --exit-code 1 \
    "$image"

printf 'Importing %s into K3s containerd\n' "$image"
docker save --output "$temporary_directory/ticketing-api.tar" "$image"
sudo k3s ctr --namespace k8s.io images import "$temporary_directory/ticketing-api.tar"

sed "s|docker.io/library/ticketing-api:local|$image|" \
    k8s/ticketing.yaml > "$temporary_directory/ticketing.yaml"
kubectl apply -f "$temporary_directory/ticketing.yaml"
kubectl rollout status deployment/ticketing-api -n ticketing --timeout=180s

# Nettoie les anciennes images inutilisées dans K3s et Docker
sudo k3s crictl rmi --prune >/dev/null 2>&1 || true
docker image prune -f >/dev/null 2>&1 || true

kubectl get svc,pods -n ticketing