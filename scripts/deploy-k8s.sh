#!/usr/bin/env bash
set -Eeuo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_root"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: ./scripts/deploy-k8s.sh [--mode internal|external]
  internal  (default) Confined ClusterIP services (ports 8000, 5000, 9090 internal only).
  external  Exposes ports 8000 (API), 5000 (Grafana), and 9090 (Prometheus) on the host via K3s ServiceLB.
EOF
    exit 1
}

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

for cmd in docker trivy kubectl k3s sudo openssl python3; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is required on this server."
done

docker info >/dev/null 2>&1 || die "Docker is unavailable or your user lacks permission."
kubectl get nodes >/dev/null 2>&1 || die "kubectl cannot access the Kubernetes cluster."

kubectl apply -f k8s/namespace.yaml

ensure_k8s_secrets() {
    local secret_key admin_email admin_password grafana_pass prom_pass prom_hash datasource_yml out_file

    secret_key="$(openssl rand -hex 32)"
    admin_email="admin@ticketing.local"
    admin_password="$(openssl rand -base64 18)"
    grafana_pass="$(openssl rand -hex 16)"
    prom_pass="$(openssl rand -hex 16)"

    if ! kubectl -n ticketing get secret ticketing-api-secrets >/dev/null 2>&1; then
        kubectl create secret generic ticketing-api-secrets -n ticketing \
            --from-literal=SECRET_KEY="$secret_key" \
            --from-literal=ADMIN_EMAIL="$admin_email" \
            --from-literal=ADMIN_PASSWORD="$admin_password"
    fi

    if ! kubectl -n ticketing get secret ticketing-monitoring-secrets >/dev/null 2>&1; then
        prom_hash="$(python3 -c "import crypt; print(crypt.crypt('${prom_pass}', crypt.mksalt(crypt.METHOD_BLOWFISH)))" 2>/dev/null || htpasswd -nbB admin "$prom_pass" | cut -d: -f2)"
        datasource_yml="$(cat <<EOF
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    access: proxy
    url: http://prometheus.ticketing.svc.cluster.local:9090
    isDefault: true
    basicAuth: true
    basicAuthUser: admin
    secureJsonData:
      basicAuthPassword: "${prom_pass}"
EOF
)"
        kubectl create secret generic ticketing-monitoring-secrets -n ticketing \
            --from-literal=GRAFANA_ADMIN_PASSWORD="$grafana_pass" \
            --from-literal=PROMETHEUS_ADMIN_PASSWORD="$prom_pass" \
            --from-literal=web-config.yml="$(printf 'basic_auth_users:\n  admin: %s\n' "$prom_hash")" \
            --from-literal=datasource.yml="$datasource_yml"
    fi

    out_file="$project_root/k8s-credentials.txt"
    if [[ ! -f "$out_file" ]]; then
        cat <<EOF > "$out_file"
================================================================================
  KUBERNETES (K3s) CREDENTIALS - DO NOT COMMIT TO GIT (chmod 600)
  Generated on: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
================================================================================

[1] Ticketing API (FastAPI)
    URL:      http://localhost:8000/docs
    Email:    ${admin_email}
    Password: ${admin_password}

[2] Grafana Monitoring Dashboard
    URL:      http://localhost:5000
    Username: admin
    Password: ${grafana_pass}

[3] Prometheus Metrics Server
    URL:      http://localhost:9090
    Username: admin
    Password: ${prom_pass}

[4] Application Signing Secret
    SECRET_KEY: ${secret_key}
================================================================================
EOF
        chmod 600 "$out_file"
    fi

    for ignore_file in .gitignore .dockerignore; do
        if [[ -f "$ignore_file" ]]; then
            grep -qxF 'k8s-credentials.txt' "$ignore_file" || printf 'k8s-credentials.txt\n' >> "$ignore_file"
        fi
    done
}

ensure_k8s_secrets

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
cp k8s/monitoring.yaml "$tmp_dir/monitoring.yaml"

if [[ "$mode" == "external" ]]; then
    sed -i 's/type: ClusterIP/type: LoadBalancer/g' "$tmp_dir/ticketing.yaml" "$tmp_dir/monitoring.yaml"
fi

kubectl delete ingress ticketing-api-ingress -n ticketing --ignore-not-found >/dev/null 2>&1

kubectl apply -f "$tmp_dir/ticketing.yaml"
kubectl apply -f "$tmp_dir/monitoring.yaml"

kubectl rollout status deployment/ticketing-api -n ticketing --timeout=180s
kubectl rollout status deployment/prometheus -n ticketing --timeout=180s
kubectl rollout status deployment/grafana -n ticketing --timeout=180s

sudo k3s crictl rmi --prune >/dev/null 2>&1 || true
docker image prune -f >/dev/null 2>&1 || true

printf '\nDeployment complete (mode: %s)\n' "$mode"
kubectl get svc,pods -n ticketing

if [[ "$mode" == "external" ]]; then
    printf '\nExternal endpoints active (see k8s-credentials.txt for logins):\n'
    printf '  - API:        http://localhost:8000/docs\n'
    printf '  - Grafana:    http://localhost:5000\n'
    printf '  - Prometheus: http://localhost:9090\n'
else
    printf '\nInternal mode active (confined). Access locally via port-forward:\n'
    printf '  kubectl port-forward -n ticketing service/ticketing-api 8000:8000\n'
    printf '  kubectl port-forward -n ticketing service/grafana 5000:5000\n'
    printf '  kubectl port-forward -n ticketing service/prometheus 9090:9090\n'
fi