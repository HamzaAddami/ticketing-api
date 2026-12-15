#!/usr/bin/env bash
set -Eeuo pipefail

action="${1:-test}"
project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_root"

secure_compose=(-p ticketing-harden -f compose.yaml)
weak_compose=(-p ticketing-weak -f compose.weak.yaml)

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

check_docker() {
    command -v docker >/dev/null 2>&1 || die "Docker CLI is not installed."
    docker compose version >/dev/null 2>&1 || die "Install the Docker Compose v2 plugin."
    docker info >/dev/null 2>&1 || die "Docker is unavailable or your user lacks permission to access it."
}

ensure_env() {
    command -v openssl >/dev/null 2>&1 || die "Install openssl to generate secure credentials."

    if [[ ! -f .env ]]; then
        cp .env.example .env
        printf 'Created .env from .env.example.\n'
    fi

    if ! grep -q '^SECRET_KEY=' .env || grep -q '^SECRET_KEY=replace-this-with-' .env; then
        secret="$(openssl rand -hex 32)"
        if grep -q '^SECRET_KEY=' .env; then
            sed -i "s|^SECRET_KEY=.*|SECRET_KEY=${secret}|" .env
        else
            printf 'SECRET_KEY=%s\n' "$secret" >> .env
        fi
        printf 'Generated a strong SECRET_KEY in .env.\n'
    fi

    if ! grep -q '^ADMIN_EMAIL=' .env; then
        printf 'ADMIN_EMAIL=admin@ticketing.local\n' >> .env
        printf 'Added default ADMIN_EMAIL in .env.\n'
    fi

    if ! grep -q '^ADMIN_PASSWORD=' .env ||
        grep -qE '^ADMIN_PASSWORD=(replace-this-|EMSI!2026)' .env; then
        admin_password="$(openssl rand -base64 18)"
        if grep -q '^ADMIN_PASSWORD=' .env; then
            sed -i "s|^ADMIN_PASSWORD=.*|ADMIN_PASSWORD=${admin_password}|" .env
        else
            printf 'ADMIN_PASSWORD=%s\n' "$admin_password" >> .env
        fi
        printf 'Generated a strong ADMIN_PASSWORD in .env.\n'
    fi

    if ! grep -q '^GRAFANA_ADMIN_PASSWORD=' .env ||
        grep -q '^GRAFANA_ADMIN_PASSWORD=replace-this-with-' .env; then
        grafana_password="$(openssl rand -hex 24)"
        if grep -q '^GRAFANA_ADMIN_PASSWORD=' .env; then
            sed -i "s|^GRAFANA_ADMIN_PASSWORD=.*|GRAFANA_ADMIN_PASSWORD=${grafana_password}|" .env
        else
            printf 'GRAFANA_ADMIN_PASSWORD=%s\n' "$grafana_password" >> .env
        fi
        printf 'Generated a strong GRAFANA_ADMIN_PASSWORD in .env.\n'
    fi

    if ! grep -q '^PROMETHEUS_ADMIN_PASSWORD=' .env ||
        grep -q '^PROMETHEUS_ADMIN_PASSWORD=replace-this-with-' .env; then
        prom_password="$(openssl rand -hex 24)"
        if grep -q '^PROMETHEUS_ADMIN_PASSWORD=' .env; then
            sed -i "s|^PROMETHEUS_ADMIN_PASSWORD=.*|PROMETHEUS_ADMIN_PASSWORD=${prom_password}|" .env
        else
            printf 'PROMETHEUS_ADMIN_PASSWORD=%s\n' "$prom_password" >> .env
        fi
        printf 'Generated a strong PROMETHEUS_ADMIN_PASSWORD in .env.\n'
    fi

    prom_password="$(grep '^PROMETHEUS_ADMIN_PASSWORD=' .env | cut -d= -f2-)"
    if [[ ! -f monitoring/web-config.yml ]] || ! grep -q 'basic_auth_users:' monitoring/web-config.yml; then
        mkdir -p monitoring
        prom_hash="$(python3 -c "import crypt; print(crypt.crypt('${prom_password}', crypt.mksalt(crypt.METHOD_BLOWFISH)))" 2>/dev/null || htpasswd -nbB admin "$prom_password" | cut -d: -f2)"
        cat <<EOF > monitoring/web-config.yml
basic_auth_users:
  admin: ${prom_hash}
EOF
        chmod 644 monitoring/web-config.yml
        printf 'Generated monitoring/web-config.yml with bcrypt hash.\n'
    fi

    chmod 600 .env
}

sync_grafana_password() {
    local compose_name="$1"
    local -n compose_files=$compose_name
    local grafana_pass
    grafana_pass="$(grep '^GRAFANA_ADMIN_PASSWORD=' .env | cut -d= -f2-)"

    if [[ -n "$grafana_pass" ]] &&
        compose "${compose_files[@]}" ps --services --filter "status=running" | grep -q '^grafana$'; then
        compose "${compose_files[@]}" exec -T grafana \
            grafana cli admin reset-admin-password "$grafana_pass" >/dev/null
        printf 'Synchronized Grafana admin password with .env.\n'
    fi
}

generate_credentials_file() {
    local out_file="$project_root/credentials.txt"
    local admin_email admin_pass grafana_pass prom_pass secret_key

    admin_email="$(grep '^ADMIN_EMAIL=' .env | cut -d= -f2-)"
    admin_pass="$(grep '^ADMIN_PASSWORD=' .env | cut -d= -f2-)"
    grafana_pass="$(grep '^GRAFANA_ADMIN_PASSWORD=' .env | cut -d= -f2-)"
    prom_pass="$(grep '^PROMETHEUS_ADMIN_PASSWORD=' .env | cut -d= -f2-)"
    secret_key="$(grep '^SECRET_KEY=' .env | cut -d= -f2-)"

    cat <<EOF > "$out_file"
================================================================================
  WARNING: SENSITIVE CREDENTIALS - DO NOT COMMIT TO GIT OR SHARE PUBLICLY
  Generated automatically on: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
  Keep this file restricted (chmod 600) and delete it after local testing.
================================================================================

[1] Ticketing API (FastAPI)
    URL:      http://127.0.0.1:8000/docs
    Email:    ${admin_email:-N/A}
    Password: ${admin_pass:-N/A}

[2] Grafana Monitoring Dashboard
    URL:      http://127.0.0.1:5000
    Username: admin
    Password: ${grafana_pass:-N/A}

[3] Prometheus Metrics Server
    URL:      http://127.0.0.1:9090
    Username: admin
    Password: ${prom_pass:-N/A}

[4] Application Signing Secret
    SECRET_KEY: ${secret_key:-N/A}
================================================================================
EOF
    chmod 600 "$out_file"

    for ignore_file in .gitignore .dockerignore; do
        if [[ -f "$ignore_file" ]]; then
            grep -qxF 'credentials.txt' "$ignore_file" || printf 'credentials.txt\n' >> "$ignore_file"
        fi
    done

    printf 'Generated %s (permissions 600).\n' "$out_file"
}

compose() {
    docker compose "$@"
}

compose_mode() {
    local compose_name="$1"
    shift
    local -n compose_files=$compose_name
    compose "${compose_files[@]}" "$@"
}

container_id() {
    local -n compose_files=$1
    local id
    id="$(compose "${compose_files[@]}" ps --quiet api)"
    [[ -n "$id" ]] || die "API container was not found. Start the service first."
    printf '%s' "$id"
}

show_container_config() {
    local id="$1"
    printf '\n=== Docker configuration for container %s ===\n' "$id"
    docker inspect --format 'Name: {{.Name}}
ID: {{.Id}}
Image: {{.Config.Image}}
State: {{.State.Status}}
Health: {{if .State.Health}}{{.State.Health.Status}}{{else}}not configured{{end}}
User: {{if .Config.User}}{{.Config.User}}{{else}}root (default){{end}}
Network mode: {{.HostConfig.NetworkMode}}
Published ports: {{json .NetworkSettings.Ports}}
Read-only root filesystem: {{.HostConfig.ReadonlyRootfs}}
Capabilities dropped: {{json .HostConfig.CapDrop}}
Security options: {{json .HostConfig.SecurityOpt}}
Mounts: {{range .Mounts}}{{.Type}} {{.Source}} -> {{.Destination}} (rw={{.RW}}); {{end}}' "$id"
}

wait_for_api() {
    local compose_name="$1"
    local -n compose_files=$compose_name
    local id health attempt

    for attempt in $(seq 1 45); do
        id="$(compose "${compose_files[@]}" ps --quiet api 2>/dev/null || true)"
        if [[ -n "$id" ]]; then
            health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}missing{{end}}' "$id" 2>/dev/null || true)"
            if [[ "$health" == "unhealthy" ]]; then
                compose "${compose_files[@]}" logs api || true
                printf 'ERROR: Docker health check failed.\n' >&2
                return 1
            fi
            if [[ "$health" == "healthy" ]] &&
                curl --fail --silent --max-time 3 http://127.0.0.1:8000/health >/dev/null 2>&1; then
                return 0
            fi
        fi
        sleep 2
    done

    compose "${compose_files[@]}" logs api || true
    printf 'ERROR: API did not become healthy within 90 seconds.\n' >&2
    return 1
}

assert_non_root() {
    local id="$1"
    local user
    user="$(docker inspect --format '{{.Config.User}}' "$id")"
    if [[ -z "$user" || "$user" == "0" || "$user" == "root" || "$user" == "0:0" ]]; then
        printf 'ERROR: Security check failed: container is running as root.\n' >&2
        return 1
    fi
}

assert_hardened() {
    local id="$1"
    local read_only cap_drop security_opt
    assert_non_root "$id"
    read_only="$(docker inspect --format '{{.HostConfig.ReadonlyRootfs}}' "$id")"
    cap_drop="$(docker inspect --format '{{json .HostConfig.CapDrop}}' "$id")"
    security_opt="$(docker inspect --format '{{json .HostConfig.SecurityOpt}}' "$id")"
    if [[ "$read_only" != "true" ]]; then
        printf 'ERROR: Security check failed: root filesystem is writable.\n' >&2
        return 1
    fi
    if [[ "$cap_drop" != *'"ALL"'* ]]; then
        printf 'ERROR: Security check failed: not all Linux capabilities are dropped.\n' >&2
        return 1
    fi
    if [[ "$security_opt" != *'no-new-privileges:true'* ]]; then
        printf 'ERROR: Security check failed: no-new-privileges is not enabled.\n' >&2
        return 1
    fi
    printf 'PASS: non-root user, read-only root filesystem, all capabilities dropped, no-new-privileges enabled.\n'
}

assert_weak() {
    local id="$1"
    local user read_only cap_drop security_opt
    user="$(docker inspect --format '{{.Config.User}}' "$id")"
    read_only="$(docker inspect --format '{{.HostConfig.ReadonlyRootfs}}' "$id")"
    cap_drop="$(docker inspect --format '{{json .HostConfig.CapDrop}}' "$id")"
    security_opt="$(docker inspect --format '{{json .HostConfig.SecurityOpt}}' "$id")"

    if [[ "$user" != "0" && "$user" != "0:0" && "$user" != "root" ]]; then
        printf 'ERROR: Weak-mode check failed: container is not running as root.\n' >&2
        return 1
    fi
    if [[ "$read_only" != "false" ]]; then
        printf 'ERROR: Weak-mode check failed: root filesystem is not writable.\n' >&2
        return 1
    fi
    if [[ "$cap_drop" != "null" && "$cap_drop" != "[]" ]]; then
        printf 'ERROR: Weak-mode check failed: capabilities are still being dropped.\n' >&2
        return 1
    fi
    if [[ "$security_opt" == *'no-new-privileges:true'* ]]; then
        printf 'ERROR: Weak-mode check failed: no-new-privileges is enabled.\n' >&2
        return 1
    fi
    printf 'EXPECTED WEAK MODE: root user, writable root filesystem, default capabilities.\n'
}

stop_modes() {
    compose "${weak_compose[@]}" down
    compose "${secure_compose[@]}" down
}

start_mode() {
    local mode="$1"
    local compose_name
    local id

    if [[ "$mode" == "harden" ]]; then
        compose_name="secure_compose"
    else
        compose_name="weak_compose"
    fi

    stop_modes
    compose_mode "$compose_name" up --detach --build --force-recreate
    wait_for_api "$compose_name"
    id="$(container_id "$compose_name")"
    show_container_config "$id"

    if [[ "$mode" == "harden" ]]; then
        assert_hardened "$id"
        sync_grafana_password "$compose_name"
        generate_credentials_file
    else
        assert_weak "$id"
    fi
    curl --fail --silent --show-error http://127.0.0.1:8000/health
    printf '\nPASS: %s mode passed HTTP and security checks.\n' "$mode"
}

run_demo() {
    start_mode weak
    start_mode harden
    printf 'PASS: weak mode was identified and hardened mode is now running.\n'
}

case "$action" in
    start|harden|weak|test|test-api|demo|status|stop) ;;
    *) die "Usage: $0 {harden|weak|test [harden|weak]|test-api|status|stop|demo}" ;;
esac

check_docker
ensure_env

case "$action" in
    start|harden)
        start_mode harden
        ;;
    weak)
        start_mode weak
        ;;
    test)
        mode="${2:-harden}"
        [[ "$mode" == "harden" || "$mode" == "weak" ]] ||
            die "Usage: $0 test {harden|weak}"
        start_mode "$mode"
        ;;
    test-api)
        start_mode harden
        run_api_tests
        ;;
    status)
        compose "${secure_compose[@]}" ps
        compose "${weak_compose[@]}" ps
        ;;
    stop)
        stop_modes
        ;;
    demo)
        run_demo
        ;;
esac