# Docker hardening lab (Ubuntu)

The Compose setup works with Docker Engine and the Docker Compose v2 plugin on
an Ubuntu host. The image uses the official Python 3.12 slim Linux image; it
does not require a Windows host. The API is published on all host IPv4
interfaces at port 8000 so it can be reached through the host's LAN IP.
Restrict access with the host firewall and use only on a trusted network; the
API uses HTTP without TLS. SQLite persists in the `ticketing-data` Docker
volume.

## Prerequisites

- Ubuntu with Docker Engine and Docker Compose v2 installed
- `curl` and `openssl`
- Permission to run `docker` without `sudo` (for example, membership in the
  `docker` group; note that Docker group membership grants root-equivalent
  privileges)

From the project directory, create local settings and a private secret:

```bash
cp -n .env.example .env
sed -i "s/^SECRET_KEY=.*/SECRET_KEY=$(openssl rand -hex 32)/" .env
chmod +x scripts/ticketing-script.sh
```

Do not commit `.env`. The script also creates it and generates a secret if it
is missing.

On a new server, `./scripts/install-lab.sh` installs these tools, K3s and
Trivy.

If the `ticketing-data` volume was created by an older image, give it to the
new UID before starting the hardened mode:

```bash
docker run --rm --user 0 -v ticketing-harden_ticketing-data:/data \
  python:3.12-slim-bookworm chown -R 10001:10001 /data
```

## Automated commands

```bash
./scripts/ticketing-script.sh harden
./scripts/ticketing-script.sh weak
./scripts/ticketing-script.sh test harden
./scripts/ticketing-script.sh test weak
./scripts/ticketing-script.sh test-api
./scripts/ticketing-script.sh status
./scripts/ticketing-script.sh stop
```

`harden` and `weak` each build and start that mode, wait for the Docker health
check, call `GET /health`, and verify the effective settings with `docker
inspect`. The script retrieves the running API container ID with Compose and
passes that ID to `docker inspect` to display its user, health, published
ports, filesystem, capabilities, security options, and mounts. Only one mode
runs at a time. The weak mode listens on `127.0.0.1` only; the hardened mode
publishes port 8000 on all host IPv4 interfaces. In hardened mode, from
another device on the same network, open
`http://<host-lan-ip>:8000/health`. `stop` preserves both SQLite volumes.

`test-api` starts the hardened stack, runs the existing `app/tests` pytest
suite inside the API container, then makes live business-flow requests to
every API route: health and metrics, registration and login, event management,
reservations and payment, and the admin reservation listing. The live checks
create a unique test user and test reservation in the persisted database; the
reservation is retained after the command exits.

To inspect the configuration manually during a test:

```bash
./scripts/ticketing-script.sh test harden
CONTAINER_ID="$(docker compose -p ticketing-harden -f compose.yaml ps --quiet api)"
docker inspect --format 'ID: {{.Id}}
Name: {{.Name}}
User: {{.Config.User}}
Health: {{if .State.Health}}{{.State.Health.Status}}{{else}}not configured{{end}}
Published ports: {{json .NetworkSettings.Ports}}
Read-only root filesystem: {{.HostConfig.ReadonlyRootfs}}
Capabilities dropped: {{json .HostConfig.CapDrop}}
Security options: {{json .HostConfig.SecurityOpt}}
Mounts: {{range .Mounts}}{{.Type}} {{.Source}} -> {{.Destination}} (rw={{.RW}}); {{end}}' "$CONTAINER_ID"
```

For the weak-mode test, use `test weak` and replace the Compose project and file
in the `CONTAINER_ID` command with `-p ticketing-weak -f compose.weak.yaml`.

## Before/after security demonstration

```bash
./scripts/ticketing-script.sh demo
```

The script starts the intentionally insecure `compose.weak.yaml` mode and
verifies that HTTP works while the process runs as root with a writable
filesystem. It then stops that mode, starts the hardened Compose service, and
verifies compliance.

The hardened container:

- Runs as the unprivileged `app` user.
- Uses a read-only root filesystem; `/app/data` and `/tmp` are the only
  writable locations.
- Drops all Linux capabilities and enables `no-new-privileges`.
- Publishes HTTP on all host IPv4 interfaces and uses a private bridge network.
- Provides an automatic `/health` Docker health check.

## Prometheus and Grafana

The hardened Compose setup also starts Prometheus and Grafana. The API exposes
Prometheus-formatted HTTP metrics at `/metrics`; Prometheus scrapes them every
15 seconds and retains 15 days of data. Grafana is provisioned with the
Prometheus datasource and a Ticketing API dashboard.

The helper script creates a random `GRAFANA_ADMIN_PASSWORD` in `.env` if it is
missing or still set to the example placeholder. If starting Compose directly,
copy `.env.example` to `.env` and replace both example secrets first. Start the
stack with `./scripts/ticketing-script.sh harden`, then open
`http://<host-ip>:5000` and sign in with username `admin` and the value of
`GRAFANA_ADMIN_PASSWORD` from `.env`. `ADMIN_EMAIL` and `ADMIN_PASSWORD` are
the Ticketing API administrator credentials, not Grafana credentials.
Grafana's container port `3000` is published as host port `5000`.
Prometheus is available on the host only, at `http://127.0.0.1:9090`. Grafana
is published on all host IPv4 interfaces; restrict access with your firewall.
Grafana keeps its user database in the `grafana-data` volume, so changing
`GRAFANA_ADMIN_PASSWORD` in `.env` does not reset an existing Grafana password.
To reset it, set a new password with
`docker exec -it ticketing-harden-grafana-1 grafana cli admin reset-admin-password '<new-password>'`
and use that same value for `GRAFANA_ADMIN_PASSWORD` in `.env`.

Capture the script output as test evidence. Inspect the effective Compose
configuration with:

```bash
docker compose -p ticketing-harden -f compose.yaml config
docker compose -p ticketing-weak -f compose.weak.yaml config
```

## Kubernetes deployment and container scanning (Ubuntu 22 + K3s)

The deployment pipeline runs entirely on the K3s server; it does not use
GitHub Actions or an image registry. Install Docker, K3s, `kubectl`, Trivy and
`sudo` on that server, and configure `kubectl` to use the local K3s cluster.
The deployment account needs permission to use Docker and run `sudo k3s ctr`.

If needed, make the K3s kubeconfig available to the deployment account:

```bash
mkdir -p ~/.kube
sudo install -m 600 -o "$USER" -g "$(id -gn)" \
  /etc/rancher/k3s/k3s.yaml ~/.kube/config
```

Create the application Secret once. Use a unique random `SECRET_KEY` and a
strong `ADMIN_PASSWORD`; do not commit these values or a Kubernetes Secret
manifest to Git:

```bash
kubectl apply -f k8s/namespace.yaml
kubectl create secret generic ticketing-api-secrets -n ticketing \
  --from-literal=SECRET_KEY="$(openssl rand -hex 32)" \
  --from-literal=ADMIN_EMAIL=admin@example.com \
  --from-literal=ADMIN_PASSWORD='<choose-a-strong-password>'
```

Run the local pipeline from the project directory:

```bash
chmod +x scripts/deploy-k8s.sh
./scripts/deploy-k8s.sh
```

The script builds the image with Docker, scans it with Trivy, and stops before
deployment if application tests fail or fixable `HIGH` or `CRITICAL`
vulnerabilities are found. If both checks pass, it imports the image into
K3s's local containerd and applies the manifests. This no-registry setup
assumes a single-node K3s cluster on this server. No image registry credentials
are needed. Trivy needs access to its vulnerability database; configure an
internal Trivy DB mirror if the server cannot access the default database
source. The Docker build also needs the Python base image and Python packages;
for a fully disconnected network, mirror those dependencies internally too.

The API is exposed as an internal `ClusterIP` service on port 80. For a local
check, run `kubectl port-forward -n ticketing service/ticketing-api 8000:80`
and open `http://127.0.0.1:8000/health`. Add an Ingress with TLS when public
access is required.

This starter deployment intentionally uses one API replica and a 1 GiB
ReadWriteOnce PVC because the application currently stores data in SQLite.
`Recreate` avoids two pods writing the same database during an update, at the
cost of brief downtime. For a highly available production deployment, move the
database to a managed PostgreSQL service before increasing replicas.