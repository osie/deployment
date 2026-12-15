#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
# OSIE Single-VM Installer (Docker Compose)
# ──────────────────────────────────────────────────────────────

INSTALL_DIR="/opt/osie"
REPO_URL="https://github.com/osie/deployment.git"

# ── Defaults (overridable via env vars) ──────────────────────
PUBLIC_HOSTNAME="${PUBLIC_HOSTNAME:-}"
ADMIN_HOSTNAME="${ADMIN_HOSTNAME:-}"
SKIP_DNS_CHECK="${SKIP_DNS_CHECK:-false}"
BRANCH="${BRANCH:-main}"

# ── Parse CLI arguments ──────────────────────────────────────
usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --hostname DOMAIN     Public hostname or IP (e.g. osie.example.com or 1.2.3.4)
  --admin-hostname DOMAIN
                        Serve the admin console at the root of its own hostname
                        (e.g. admin.osie.example.com); needs a domain as --hostname
  --skip-dns-check      Skip DNS verification
  --branch BRANCH       Git branch to clone (default: main)
  -h, --help            Show this help message

Environment variables:
  PUBLIC_HOSTNAME       Same as --hostname
  ADMIN_HOSTNAME        Same as --admin-hostname
  SKIP_DNS_CHECK        Set to "true" to skip DNS check
  BRANCH                Same as --branch

When a domain is provided, Caddy obtains a Let's Encrypt certificate.
When an IP or localhost is provided, Caddy uses its internal CA.
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --hostname)       PUBLIC_HOSTNAME="$2"; shift 2 ;;
        --admin-hostname) ADMIN_HOSTNAME="$2"; shift 2 ;;
        --skip-dns-check) SKIP_DNS_CHECK=true; shift ;;
        --branch)         BRANCH="$2"; shift 2 ;;
        -h|--help)  usage ;;
        *) echo "Unknown option: $1"; usage ;;
    esac
done

# ── Helper functions ──────────────────────────────────────────

log()  { echo -e "\033[1;34m[OSIE]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; exit 1; }

# read from /dev/tty so prompts work even when piped (curl | bash)
ask() { read -rp "$1" "$2" </dev/tty; }

require_root() {
    if [[ $EUID -ne 0 ]]; then
        err "This script must be run as root (or with sudo)."
    fi
}

generate_secret() {
    openssl rand -base64 32 | tr -d '/+=' | head -c 32
}

get_public_ipv4s() {
    ip -4 addr show scope global 2>/dev/null \
        | grep -oP 'inet \K[0-9.]+' \
        || hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^$' \
        || true
}

# ── Interactive prompts ───────────────────────────────────────

prompt_address() {
    if [[ -n "$PUBLIC_HOSTNAME" ]]; then
        log "Public hostname: $PUBLIC_HOSTNAME"
        return
    fi

    echo ""
    log "How should OSIE be exposed?"
    echo ""
    echo "    1) Public domain with automatic HTTPS (Let's Encrypt)"
    echo "    2) IP address with self-signed certificate"
    echo ""
    ask "Choose [1/2]: " choice

    case "$choice" in
        1)
            ask "Public hostname (e.g. osie.example.com): " PUBLIC_HOSTNAME
            [[ -z "$PUBLIC_HOSTNAME" ]] && err "Public hostname is required."
            log "Public hostname: $PUBLIC_HOSTNAME"
            ;;
        2)
            prompt_ip_mode
            ;;
        *)
            err "Invalid choice."
            ;;
    esac
}

prompt_ip_mode() {
    local ips
    ips=$(get_public_ipv4s)

    if [[ -z "$ips" ]]; then
        warn "Could not detect any IPv4 addresses."
        ask "Enter the IPv4 address to use: " PUBLIC_HOSTNAME
    else
        echo ""
        log "Detected IPv4 addresses:"
        echo ""
        local i=1
        local ip_array=()
        while IFS= read -r ip; do
            echo "    ${i}) ${ip}"
            ip_array+=("$ip")
            ((i++))
        done <<< "$ips"
        echo ""

        if [[ ${#ip_array[@]} -eq 1 ]]; then
            PUBLIC_HOSTNAME="${ip_array[0]}"
            log "Using ${PUBLIC_HOSTNAME}"
        else
            ask "Select IP [1]: " ip_choice
            ip_choice="${ip_choice:-1}"
            PUBLIC_HOSTNAME="${ip_array[$((ip_choice - 1))]}"
        fi
    fi

    log "OSIE will be available at https://${PUBLIC_HOSTNAME} (self-signed certificate)"
}

# ── DNS verification (domain mode only) ──────────────────────

get_ns_for_domain() {
    local domain="$1"
    local zone="$domain"
    while [[ "$zone" == *.* ]]; do
        ns=$(dig +short +time=2 +tries=1 NS "$zone" 2>/dev/null | head -1 || true)
        if [[ -n "$ns" ]]; then
            echo "$ns"
            return
        fi
        zone="${zone#*.}"
    done
    echo ""
}

is_domain() {
    [[ -n "$PUBLIC_HOSTNAME" ]] \
        && [[ "$PUBLIC_HOSTNAME" != "localhost" ]] \
        && ! [[ "$PUBLIC_HOSTNAME" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

verify_dns() {
    is_domain || return 0
    [[ "$SKIP_DNS_CHECK" == "true" ]] && { log "Skipping DNS check."; return 0; }

    local ips
    ips=$(get_public_ipv4s)

    echo ""
    log "Please create a DNS A record pointing to this server:"
    echo ""
    echo "    ${PUBLIC_HOSTNAME}  ->  one of the following IPs:"
    echo ""
    if [[ -n "$ips" ]]; then
        while IFS= read -r ip; do
            echo "        $ip"
        done <<< "$ips"
    else
        warn "Could not detect public IPs. Use your server's public IP address."
    fi
    echo ""
    ask "Press Enter once you have configured the DNS record..." _

    log "Checking DNS propagation (querying authoritative nameserver)..."

    local ns
    ns=$(get_ns_for_domain "$PUBLIC_HOSTNAME")
    if [[ -z "$ns" ]]; then
        warn "Could not determine authoritative NS. Falling back to direct dig."
        ns=""
    fi

    local resolved=""
    local attempts=0
    local max_attempts=60

    while [[ $attempts -lt $max_attempts ]]; do
        if [[ -n "$ns" ]]; then
            resolved=$(dig +short +time=2 +tries=1 A "$PUBLIC_HOSTNAME" "@${ns}" 2>/dev/null | head -1 || true)
        else
            resolved=$(dig +short +time=2 +tries=1 A "$PUBLIC_HOSTNAME" 2>/dev/null | head -1 || true)
        fi

        if [[ -n "$resolved" ]]; then
            if [[ -n "$ips" ]] && echo "$ips" | grep -qF "$resolved"; then
                log "DNS verified: $PUBLIC_HOSTNAME -> $resolved"
                return 0
            elif [[ -n "$resolved" ]]; then
                warn "DNS resolves to $resolved (not matching detected server IPs)."
                ask "Continue anyway? [y/N]: " yn
                if [[ "${yn,,}" == "y" ]]; then
                    return 0
                fi
                ask "Press Enter to retry..." _
                attempts=0
                continue
            fi
        fi

        attempts=$((attempts + 1))
        printf "\r\033[1;34m[OSIE]\033[0m Waiting for DNS... (%d/%d)" "$attempts" "$max_attempts"
        sleep 3
    done

    echo ""
    err "DNS verification timed out after $((max_attempts * 3)) seconds. Please verify your DNS configuration."
}

# ── Prerequisites ─────────────────────────────────────────────

install_prerequisites() {
    log "Checking required tools..."

    local required=(git curl openssl)
    is_domain && required+=(dig)

    local missing=()
    for cmd in "${required[@]}"; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        log "All prerequisites available."
        return 0
    fi

    log "Installing missing tools: ${missing[*]}"

    local distro
    distro=$(detect_distro)

    case "$distro" in
        ubuntu|debian)
            apt-get update -y
            local pkgs=()
            for cmd in "${missing[@]}"; do
                case "$cmd" in
                    git)      pkgs+=("git") ;;
                    dig)      pkgs+=("dnsutils") ;;
                    curl)     pkgs+=("curl") ;;
                    openssl)  pkgs+=("openssl") ;;
                esac
            done
            apt-get install -y "${pkgs[@]}"
            ;;
        rhel|almalinux|rocky|centos)
            local pkgs=()
            for cmd in "${missing[@]}"; do
                case "$cmd" in
                    git)      pkgs+=("git") ;;
                    dig)      pkgs+=("bind-utils") ;;
                    curl)     pkgs+=("curl") ;;
                    openssl)  pkgs+=("openssl") ;;
                esac
            done
            dnf install -y "${pkgs[@]}"
            ;;
        *)
            err "Cannot install prerequisites on unsupported distro: $distro. Please install manually: ${missing[*]}"
            ;;
    esac

    log "Prerequisites installed."
}

# ── Docker installation ───────────────────────────────────────

detect_distro() {
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        echo "${ID}"
    else
        err "Cannot detect Linux distribution. /etc/os-release not found."
    fi
}

install_docker() {
    if command -v docker &>/dev/null; then
        log "Docker is already installed: $(docker --version)"
        return 0
    fi

    log "Installing Docker..."

    local distro
    distro=$(detect_distro)

    case "$distro" in
        ubuntu|debian)
            apt-get remove -y docker.io docker-doc docker-compose podman-docker containerd runc 2>/dev/null || true

            apt-get update -y
            apt-get install -y ca-certificates curl gnupg

            install -m 0755 -d /etc/apt/keyrings
            curl -fsSL "https://download.docker.com/linux/${distro}/gpg" -o /etc/apt/keyrings/docker.asc
            chmod a+r /etc/apt/keyrings/docker.asc

            echo \
                "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${distro} \
                $(. /etc/os-release && echo "${VERSION_CODENAME}") stable" \
                > /etc/apt/sources.list.d/docker.list

            apt-get update -y
            apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
            ;;

        rhel|almalinux|rocky|centos)
            dnf remove -y docker docker-client docker-client-latest docker-common \
                docker-latest docker-latest-logrotate docker-logrotate docker-engine 2>/dev/null || true

            dnf install -y dnf-plugins-core

            dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo 2>/dev/null \
                || dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo

            dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
            ;;

        *)
            err "Unsupported distribution: $distro. Supported: ubuntu, debian, rhel, almalinux, rocky, centos."
            ;;
    esac

    systemctl enable --now docker
    log "Docker installed successfully: $(docker --version)"
}

# ── Installation ──────────────────────────────────────────────

install_files() {
    log "Installing OSIE to ${INSTALL_DIR}..."

    mkdir -p "${INSTALL_DIR}"

    # Clone the repository (shallow, temporary)
    local tmp_repo
    tmp_repo=$(mktemp -d)
    trap 'rm -rf "${tmp_repo}"' EXIT

    log "Cloning osie/deployment (branch: ${BRANCH})..."
    git clone --depth 1 --branch "${BRANCH}" "${REPO_URL}" "${tmp_repo}"

    local src="${tmp_repo}/docker-compose"

    # Copy files (clean target dirs to ensure idempotency)
    cp "${src}/docker-compose.base.yml"       "${INSTALL_DIR}/"
    cp "${src}/docker-compose.caddy.prod.yml" "${INSTALL_DIR}/docker-compose.yml"
    rm -rf "${INSTALL_DIR}/config" "${INSTALL_DIR}/caddy"
    cp -r "${src}/config"                     "${INSTALL_DIR}/"
    cp -r "${src}/caddy"                      "${INSTALL_DIR}/"
    write_admin_site

    # Clean up clone
    rm -rf "${tmp_repo}"
    trap - EXIT

    # Generate .env (preserves secrets across re-installs)
    generate_env

    # Set permissions
    chown -R root:root "${INSTALL_DIR}"
    chmod 755 "${INSTALL_DIR}"

    log "Files installed to ${INSTALL_DIR}"
}

keep_admin_hostname() {
    if [[ -z "$ADMIN_HOSTNAME" && -f "${INSTALL_DIR}/.env" ]]; then
        ADMIN_HOSTNAME=$(grep -oP '^ADMIN_HOSTNAME=\K.*' "${INSTALL_DIR}/.env" 2>/dev/null || true)
    fi
    [[ -z "$ADMIN_HOSTNAME" ]] || is_domain || err "--admin-hostname needs a domain as the public hostname, not ${PUBLIC_HOSTNAME}."
}

write_admin_site() {
    [[ -z "$ADMIN_HOSTNAME" ]] && return 0
    mkdir -p "${INSTALL_DIR}/caddy/sites"
    cat > "${INSTALL_DIR}/caddy/sites/admin.caddy" <<CADDYEOF
${ADMIN_HOSTNAME} {
    reverse_proxy osie-admin:80
}
CADDYEOF
}

generate_env() {
    local mongodb_password rabbitmq_password encryption_key admin_lines=""

    # Reuse existing secrets on re-install
    if [[ -f "${INSTALL_DIR}/.env" ]]; then
        mongodb_password=$(grep -oP '^MONGODB_PASSWORD=\K.*' "${INSTALL_DIR}/.env" 2>/dev/null || true)
        rabbitmq_password=$(grep -oP '^RABBITMQ_PASSWORD=\K.*' "${INSTALL_DIR}/.env" 2>/dev/null || true)
        encryption_key=$(grep -oP '^OSIE_ENCRYPTION_KEY=\K.*' "${INSTALL_DIR}/.env" 2>/dev/null || true)
    fi

    if [[ -n "$ADMIN_HOSTNAME" ]]; then
        admin_lines="
ADMIN_HOSTNAME=${ADMIN_HOSTNAME}
OSIE_ADMIN_CONTEXT_PREFIX="
    fi

    mongodb_password="${mongodb_password:-$(generate_secret)}"
    rabbitmq_password="${rabbitmq_password:-$(generate_secret)}"
    encryption_key="${encryption_key:-$(openssl rand -base64 32)}"

    cat > "${INSTALL_DIR}/.env" <<ENVEOF
# OSIE — generated by install.sh on $(date -u +"%Y-%m-%dT%H:%M:%SZ")

PUBLIC_HOSTNAME=${PUBLIC_HOSTNAME}${admin_lines}

MONGODB_PASSWORD=${mongodb_password}
RABBITMQ_PASSWORD=${rabbitmq_password}
OSIE_ENCRYPTION_KEY=${encryption_key}

OSIE_API_VERSION=latest
OSIE_UI_VERSION=latest
OSIE_ADMIN_VERSION=latest
ENVEOF

    chmod 600 "${INSTALL_DIR}/.env"
}

start_services() {
    log "Starting OSIE services..."

    cd "${INSTALL_DIR}"

    log "Pulling the images..."
    docker compose pull

    log "Upgrading the database: indexes and data migrations of this release (on a large database this can take an hour)..."
    docker compose run --rm osie-api-upgrade

    docker compose up -d --force-recreate

    log "OSIE is starting up. It may take a minute for all services to become healthy."
    log ""
    log "  URL:  https://${PUBLIC_HOSTNAME}"
    if [[ -n "$ADMIN_HOSTNAME" ]]; then
        log "  Admin console:  https://${ADMIN_HOSTNAME} (point its DNS name at this server)"
    else
        log "  Admin console:  https://${PUBLIC_HOSTNAME}/osie_admin/"
    fi
    if ! is_domain; then
        log "  NOTE: Using a self-signed certificate. Your browser will show a security warning."
    fi
    log ""
    log "  Install directory:  ${INSTALL_DIR}"
    log "  Environment:        ${INSTALL_DIR}/.env"
    log "  Caddyfile:          ${INSTALL_DIR}/caddy/Caddyfile"
    log ""
    log "Useful commands:"
    log "  cd ${INSTALL_DIR} && docker compose logs -f"
    log "  cd ${INSTALL_DIR} && docker compose ps"
    log "  cd ${INSTALL_DIR} && docker compose down"
}

# ── Main ──────────────────────────────────────────────────────

main() {
    echo ""
    echo "  ╔═══════════════════════════════════════╗"
    echo "  ║        OSIE Installer (v1.0)          ║"
    echo "  ╚═══════════════════════════════════════╝"
    echo ""

    require_root
    prompt_address
    keep_admin_hostname
    install_prerequisites
    verify_dns
    install_docker
    install_files
    start_services

    log "Installation complete!"
}

main
