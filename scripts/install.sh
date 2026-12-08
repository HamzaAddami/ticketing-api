#!/usr/bin/env bash
# Installs Docker, K3s (Kubernetes) and Trivy on Ubuntu/Debian.
# Usage: ./install-lab.sh   (normal user with sudo rights, not root)
set -Eeuo pipefail

TRIVY_VERSION="${TRIVY_VERSION:-0.77.0}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '\n==> %s\n' "$*"; }

[[ $EUID -ne 0 ]] || die "Run this script without sudo."
command -v apt-get >/dev/null 2>&1 || die "Ubuntu or Debian is required."

case "$(uname -m)" in
    x86_64) trivy_arch="Linux-64bit" ;;
    aarch64) trivy_arch="Linux-ARM64" ;;
    *) die "Unsupported architecture: $(uname -m)" ;;
esac

sudo -v

info "Base packages"
sudo apt-get update
sudo apt-get install -y ca-certificates curl wget openssl

info "Docker"
if ! command -v docker >/dev/null 2>&1; then
    sudo apt-get install -y docker.io
fi
sudo systemctl enable --now docker
sudo usermod -aG docker "$USER"

info "K3s"
if ! command -v k3s >/dev/null 2>&1; then
    curl -sfL https://get.k3s.io | sh -
fi
sudo systemctl enable --now k3s

info "Configuring kubectl"
mkdir -p "$HOME/.kube"
if [[ -f "$HOME/.kube/config" ]]; then
    cp "$HOME/.kube/config" "$HOME/.kube/config.bak.$(date +%s)"
fi
sudo install -m 600 -o "$(id -u)" -g "$(id -g)" \
    /etc/rancher/k3s/k3s.yaml "$HOME/.kube/config"
export KUBECONFIG="$HOME/.kube/config"
for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    if [[ -f "$rc" ]] && ! grep -q 'KUBECONFIG=' "$rc"; then
        printf '\nexport KUBECONFIG="$HOME/.kube/config"\n' >> "$rc"
    fi
done

info "Waiting for the Kubernetes node"
ready=false
for _ in $(seq 1 60); do
    if kubectl wait --for=condition=Ready node --all --timeout=5s >/dev/null 2>&1; then
        ready=true
        break
    fi
    sleep 3
done
[[ "$ready" == true ]] || die "Node is not ready. Check: sudo journalctl -u k3s -n 50"

info "Trivy $TRIVY_VERSION"
if trivy --version 2>/dev/null | grep -qx "Version: $TRIVY_VERSION"; then
    printf 'Already installed.\n'
else
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    base="https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}"
    deb="trivy_${TRIVY_VERSION}_${trivy_arch}.deb"
    sums="trivy_${TRIVY_VERSION}_checksums.txt"
    wget -q -P "$tmp" "$base/$deb" "$base/$sums"
    (cd "$tmp" && sha256sum --ignore-missing -c "$sums") || die "Invalid checksum."
    sudo dpkg -i "$tmp/$deb"
fi

info "Result"
kubectl get nodes
trivy --version
printf '\nDone. Log out and back in to use Docker without sudo.\n'