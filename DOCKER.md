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
runs at a time; both publish port 8000 on all host IPv4 interfaces. From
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
Prometheus is available at `http://<host-ip>:9090`. Both monitoring interfaces
are published on all host IPv4 interfaces; restrict access with your firewall.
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
