# Docker and Kubernetes Guide

This project is a FastAPI ticketing API backed by SQLite. Docker Compose runs
the API with Prometheus and Grafana; an intentionally insecure Compose file is
also provided for a local hardening demonstration. The Kubernetes manifests
deploy a single API instance with persistent SQLite storage.

The helper scripts and commands below use Bash and are intended for Ubuntu or
Debian. On Windows, use WSL with Docker access or adapt the commands for your
shell.

## Requirements

- Docker Engine and the Docker Compose v2 plugin
- Bash, `curl`, and `openssl` for the Compose helper
- For Kubernetes deployment: K3s, `kubectl`, Trivy, and `sudo`

On a new Ubuntu/Debian host, the installer sets up Docker, Compose, K3s,
`kubectl` configuration, and Trivy:

```bash
chmod +x scripts/install.sh scripts/ticketing-script.sh scripts/deploy-k8s.sh
./scripts/install.sh
```

Log out and back in (or run `newgrp docker`) after installation to refresh
Docker group membership. Membership in the `docker` group grants
root-equivalent access to the host.

## Run with Docker Compose

From the project directory, start the hardened stack:

```bash
./scripts/ticketing-script.sh harden
```

On its first run, the helper copies `.env.example` to `.env` if needed,
replaces placeholder values with generated secrets, creates
`monitoring/web-config.yml` for Prometheus basic authentication, and writes
the generated credentials to `credentials.txt`. The credentials file is
sensitive; keep it private and do not commit or share it. The script sets its
permissions to `600`.

The helper then stops either Compose mode if already running, builds and starts
the hardened stack, waits for the API health check, checks its container
security settings, and requests `/health`. The SQLite database is stored in
the `ticketing-harden_ticketing-data` Docker volume and survives `stop`.

Available helper commands:

| Command | Behavior |
| --- | --- |
| `./scripts/ticketing-script.sh harden` | Build and start the API, Prometheus, and Grafana with the hardened Compose configuration. |
| `./scripts/ticketing-script.sh start` | Same as `harden`. |
| `./scripts/ticketing-script.sh weak` | Start the API using the intentionally insecure configuration. |
| `./scripts/ticketing-script.sh test harden` | Start hardened mode and verify its health and security settings. |
| `./scripts/ticketing-script.sh test weak` | Start weak mode and verify its expected insecure settings. |
| `./scripts/ticketing-script.sh demo` | Verify weak mode, then stop it and start hardened mode. |
| `./scripts/ticketing-script.sh status` | Show the status of both Compose projects. |
| `./scripts/ticketing-script.sh stop` | Stop both projects without deleting their volumes. |

The helper checks Docker and prepares `.env` when invoked, including for
`status` and `stop`. Use `docker compose down --volumes` only if you intend to
permanently delete the corresponding database or monitoring data.

### Hardened and weak configurations

The normal stack is defined in `compose.yaml`. Its API container:

- Runs as UID `10001`, not root.
- Has a read-only root filesystem; `/app/data` is a persistent writable
  volume and `/tmp` is a small temporary filesystem.
- Drops all Linux capabilities and enables `no-new-privileges`.
- Uses a private Compose bridge network and has a Docker health check for
  `/health`.

The lab-only `compose.weak.yaml` deliberately runs the API as root with
`privileged: true`, a writable root filesystem, and default capabilities. Do
not use weak mode outside a disposable, isolated test environment.

Both Compose files publish the API on `0.0.0.0:8000`. The hardened file also
publishes Grafana on `0.0.0.0:5000` and Prometheus on `0.0.0.0:9090`; these
ports are not host-only. Restrict access with a firewall and use only on a
trusted network. The services use HTTP without TLS.

If upgrading a SQLite volume created by a previous root-running image, its
files may need ownership changed before hardened mode can write to them:

```bash
docker run --rm --user 0 \
  -v ticketing-harden_ticketing-data:/data \
  python:3.12-slim-bookworm chown -R 10001:10001 /data
```

### Service URLs and credentials

After starting hardened mode:

| Service | URL | Credentials |
| --- | --- | --- |
| API health | `http://localhost:8000/health` | None |
| API documentation | `http://localhost:8000/docs` | The docs page itself is not protected by the API admin credentials. |
| API admin account | `http://localhost:8000` | `ADMIN_EMAIL` and `ADMIN_PASSWORD` from `.env`; use these to log in to the API. |
| Prometheus | `http://localhost:9090` | Username `admin`; `PROMETHEUS_ADMIN_PASSWORD` from `.env`. |
| Grafana | `http://localhost:5000` | Username `admin`; `GRAFANA_ADMIN_PASSWORD` from `.env`. |

The API creates the configured admin user at startup only if that email is
not already in the database. Changing `ADMIN_PASSWORD` does not reset an
existing user's password. Grafana also persists its own user database in the
`grafana-data` volume; changing its environment password does not reset an
existing Grafana account. The helper attempts to synchronize the running
Grafana password when starting hardened mode.

The API exposes Prometheus metrics at `/metrics`. Prometheus scrapes this
endpoint every 15 seconds and retains 15 days of data. Prometheus's published
web interface is protected by the generated basic-auth configuration;
Grafana is provisioned with the Prometheus datasource and the project
dashboard.

To inspect the API container's effective configuration:

```bash
CONTAINER_ID="$(docker compose -p ticketing-harden -f compose.yaml ps --quiet api)"
docker inspect --format 'Name: {{.Name}}
User: {{.Config.User}}
Health: {{if .State.Health}}{{.State.Health.Status}}{{else}}not configured{{end}}
Published ports: {{json .NetworkSettings.Ports}}
Read-only root filesystem: {{.HostConfig.ReadonlyRootfs}}
Capabilities dropped: {{json .HostConfig.CapDrop}}
Security options: {{json .HostConfig.SecurityOpt}}
Mounts: {{range .Mounts}}{{.Type}} {{.Source}} -> {{.Destination}} (rw={{.RW}}); {{end}}' "$CONTAINER_ID"
```

For weak mode, replace `-p ticketing-harden -f compose.yaml` with
`-p ticketing-weak -f compose.weak.yaml`.

### Running application tests in Docker

The Kubernetes deployment script runs the existing pytest suite inside the
built image. To run that same suite directly:

```bash
docker build -t ticketing-api .
docker run --rm -e SECRET_KEY=test-only-not-a-real-secret \
  ticketing-api python -m pytest app/tests -p no:cacheprovider
```

The helper currently accepts a `test-api` action but calls a test function
that is not defined in `scripts/ticketing-script.sh`; use the Docker commands
above to run the test suite.

## Deploy to Kubernetes (K3s)

The deployment uses a locally built image imported into K3s's containerd; it
does not push to a registry. It assumes the commands run on the K3s host, with
Docker access and permission to run `sudo k3s ctr`.

If needed, copy the K3s kubeconfig for the current user:

```bash
mkdir -p ~/.kube
sudo install -m 600 -o "$USER" -g "$(id -gn)" \
  /etc/rancher/k3s/k3s.yaml ~/.kube/config
export KUBECONFIG="$HOME/.kube/config"
```

Create the namespace and application Secret once. Use a strong password and
keep the secret values private:

```bash
kubectl apply -f k8s/namespace.yaml
kubectl create secret generic ticketing-api-secrets -n ticketing \
  --from-literal=SECRET_KEY="$(openssl rand -hex 32)" \
  --from-literal=ADMIN_EMAIL=admin@example.com \
  --from-literal=ADMIN_PASSWORD='<replace-with-a-strong-password>'
```

The deployment script requires `SECRET_KEY`, `ADMIN_EMAIL`, and
`ADMIN_PASSWORD` in that Kubernetes Secret. It then performs a Trivy
configuration scan, builds the image, runs pytest, scans for fixable HIGH and
CRITICAL image vulnerabilities, imports the image into K3s, applies
`k8s/ticketing.yaml`, and waits for the deployment rollout:

```bash
./scripts/deploy-k8s.sh
```

The manifest creates a single API replica, a 1 GiB persistent volume claim,
and an internal `ClusterIP` service. It disables demo-data seeding and applies
non-root, read-only filesystem, dropped-capability, and resource-limit
settings. SQLite and the single-writer volume are why the deployment uses one
replica and a `Recreate` strategy; move to a shared database such as PostgreSQL
before scaling the API.

Check the pod and reach the API locally with port forwarding:

```bash
kubectl get pods -n ticketing
kubectl port-forward -n ticketing service/ticketing-api 8000:80
```

Then open `http://127.0.0.1:8000/health`; a healthy API returns
`{"status":"ok"}`. The service is not publicly exposed by the manifest. Add
an ingress and TLS configuration if external access is required.

## Security notes

- Do not commit `.env`, `credentials.txt`, `monitoring/web-config.yml`, or
  Kubernetes Secret values.
- Restrict published Compose ports `8000`, `5000`, and `9090` with the host
  firewall. The API and monitoring endpoints use HTTP without TLS.
- Weak mode is deliberately privileged and should only be used for the local
  hardening demonstration.
- For production/high availability, review the deployment and migrate from
  SQLite before running multiple API replicas.
