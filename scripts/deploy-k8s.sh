#!/usr/bin/env bash
set -Eeuo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_root"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: ./scripts/deploy-k8s.sh [--mode internal|external]
  internal  (default) Confined ClusterIP service only.
  external  Exposes the API on port 80 via K3s Traefik Ingress.
EOF
    exit 1
}

# Empêche l'exécution avec sudo (qui casse $HOME/.kube/config)
[[ $EUID -ne 0 ]] || die "Do not run this script with sudo. Run as your normal user: ./scripts/deploy-k8s.sh"

mode="internal"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode) [[ $# -ge 2 ]] || usage; mode="$2"; shift 2 ;;
        --mode=*) mode="${1#*=}"; shift ;;
        -h|--help) usage ;;
        *) die "Unknown option: $1 (use --mode internal or --mode external)" ;;
    esac
done

case "$mode" in
    internal|external) ;;
    *) die "Invalid mode '$mode'. Allowed values: internal, external" ;;
esac

for cmd in docker trivy kubectl k3s sudo openssl; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is required on this server."
done

docker info >/dev/null 2>&1 || die "Docker is unavailable or your user lacks permission."
kubectl get nodes >/dev/null 2>&1 || die "kubectl cannot access the Kubernetes cluster."

kubectl apply -f k8s/namespace.yaml

ensure_k8s_secret() {
    local secret_keys secret_key admin_email admin_password out_file
    secret_keys="$(kubectl -n ticketing get secret ticketing-api-secrets -o jsonpath='{.data}' 2>/dev/null || true)"

    if [[ -n "$secret_keys" ]] &&
        grep -q '"SECRET_KEY"' <<< "$secret_keys" &&
        grep -q '"ADMIN_EMAIL"' <<< "$secret_keys" &&
        grep -q '"ADMIN_PASSWORD"' <<< "$secret_keys"; then
        printf 'Using existing ticketing-api-secrets Secret in namespace ticketing.\n'
        return 0
    fi

    # Récupère les valeurs depuis .env si disponible, sinon génère des secrets forts
    if [[ -f .env ]]; then
        secret_key="$(grep '^SECRET_KEY=' .env | cut -d= -f2- || true)"
        admin_email="$(grep '^ADMIN_EMAIL=' .env | cut -d= -f2- || true)"
        admin_password="$(grep '^ADMIN_PASSWORD=' .env | cut -d= -f2- || true)"
    fi

    [[ -n "${secret_key:-}" && "$secret_key" != replace-this-with-* ]] || secret_key="$(openssl rand -hex 32)"
    [[ -n "${admin_email:-}" ]] || admin_email="admin@ticketing.local"
    [[ -n "${admin_password:-}" && "$admin_password" != replace-this-* ]] || admin_password="$(openssl rand -base64 18)"

    kubectl create secret generic ticketing-api-secrets -n ticketing \
        --from-literal=SECRET_KEY="$secret_key" \
        --from-literal=ADMIN_EMAIL="$admin_email" \
        --from-literal=ADMIN_PASSWORD="$admin_password" \
        --dry-run=client -o yaml | kubectl apply -f -

    out_file="$project_root/k8s-credentials.txt"
    cat <<EOF > "$out_file"
================================================================================
  WARNING: SENSITIVE KUBERNETES CREDENTIALS - DO NOT COMMIT TO GIT
  Generated on: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
================================================================================
ADMIN_EMAIL:    ${admin_email}
ADMIN_PASSWORD: ${admin_password}
SECRET_KEY:     ${secret_key}
================================================================================
EOF
    chmod 600 "$out_file"

    for ignore_file in .gitignore .dockerignore; do
        if [[ -f "$ignore_file" ]]; then
            grep -qxF 'k8s-credentials.txt' "$ignore_file" || printf 'k8s-credentials.txt\n' >> "$ignore_file"
        fi
    done

    printf 'Created ticketing-api-secrets automatically and saved credentials to k8s-credentials.txt (chmod 600).\n'
}

ensure_k8s_secret

printf 'Scanning Dockerfile and Kubernetes manifests with Trivy\n'
trivy config --severity CRITICAL,HIGH --exit-code 1 Dockerfile
trivy config --severity CRITICAL,HIGH --exit-code 1 k8s/

image_tag="$(date -u +%Y%m%d%H%M%S)"
image="docker.io/library/ticketing-api:${image_tag}"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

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
docker save --output "$tmp_dir/ticketing-api.tar" "$image"
sudo k3s ctr --namespace k8s.io images import "$tmp_dir/ticketing-api.tar"

sed "s|docker.io/library/ticketing-api:local|$image|" k8s/ticketing.yaml > "$tmp_dir/ticketing.yaml"

if [[ "$mode" == "external" ]]; then
    cat <<'EOF' >> "$tmp_dir/ticketing.yaml"
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: ticketing-api-ingress
  namespace: ticketing
spec:
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ticketing-api
                port:
                  number: 80
EOF
    trivy config --severity CRITICAL,HIGH --exit-code 1 "$tmp_dir/ticketing.yaml"
    kubectl apply -f "$tmp_dir/ticketing.yaml"
else
    kubectl apply -f "$tmp_dir/ticketing.yaml"
    kubectl delete ingress ticketing-api-ingress -n ticketing --ignore-not-found >/dev/null 2>&1
fi

kubectl rollout status deployment/ticketing-api -n ticketing --timeout=180s
sudo k3s crictl rmi --prune >/dev/null 2>&1 || true
docker image prune -f >/dev/null 2>&1 || true

printf '\nDeployment complete (mode: %s)\n' "$mode"
kubectl get svc,ingress,pods -n ticketing

if [[ "$mode" == "external" ]]; then
    host_ip="$(hostname -I | awk '{print $1}')"
    printf '\nExternal access active: http://%s/health  |  http://%s/docs\n' "$host_ip" "$host_ip"
else
    printf '\nInternal mode active (confined). Access locally via:\n  kubectl port-forward -n ticketing service/ticketing-api 8000:80\n'
fi