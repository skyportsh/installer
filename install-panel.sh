#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
#  Skyport Panel Installer
# ──────────────────────────────────────────────────────────────

TMP_UI_DIR=""
VERIFY_CHECKSUM="${SKYPORT_PANEL_SHA256:-}"
UI_CHECKSUM="${SKYPORT_UI_SHA256:-}"

cleanup_tmp() {
    if [[ -n "$TMP_UI_DIR" && -d "$TMP_UI_DIR" ]]; then
        rm -rf "$TMP_UI_DIR"
    fi
}
trap cleanup_tmp EXIT

usage() {
    cat <<'EOF'
Usage: install-panel.sh [OPTIONS]

Options:
  --verify-checksum <sha256>     Expected SHA-256 digest for the panel release tarball
  --verify-ui-checksum <sha256>  Expected SHA-256 digest when remotely fetching lib/ui.sh
  -h, --help                     Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --verify-checksum)
            [[ $# -ge 2 ]] || { echo "Error: --verify-checksum requires a SHA-256 argument." >&2; exit 1; }
            VERIFY_CHECKSUM="$2"
            shift 2
            ;;
        --verify-checksum=*)
            VERIFY_CHECKSUM="${1#*=}"
            shift
            ;;
        --verify-ui-checksum)
            [[ $# -ge 2 ]] || { echo "Error: --verify-ui-checksum requires a SHA-256 argument." >&2; exit 1; }
            UI_CHECKSUM="$2"
            shift 2
            ;;
        --verify-ui-checksum=*)
            UI_CHECKSUM="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLER_DIR="$SCRIPT_DIR"
if [[ ! -f "$INSTALLER_DIR/lib/ui.sh" ]]; then
    TMP_UI_DIR=$(umask 077 && mktemp -d)
    chmod 700 "$TMP_UI_DIR"
    INSTALLER_DIR="$TMP_UI_DIR"
    mkdir -p "$INSTALLER_DIR/lib"
    if ! command -v curl >/dev/null 2>&1; then
        apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq curl >/dev/null 2>&1
    fi
    RAW_BASE="https://raw.githubusercontent.com/skyportsh/installer/main"
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 \
        "${RAW_BASE}/lib/ui.sh" -o "$INSTALLER_DIR/lib/ui.sh"
    if [[ -n "$UI_CHECKSUM" ]]; then
        [[ "$UI_CHECKSUM" =~ ^[0-9a-fA-F]{64}$ ]] || { echo "Error: invalid --verify-ui-checksum SHA-256 format." >&2; exit 1; }
        actual_ui_sha=$(sha256sum "$INSTALLER_DIR/lib/ui.sh" | awk '{print tolower($1)}')
        if [[ "$actual_ui_sha" != "${UI_CHECKSUM,,}" ]]; then
            echo "Error: SHA-256 mismatch for remote lib/ui.sh (expected ${UI_CHECKSUM,,}, got ${actual_ui_sha})." >&2
            exit 1
        fi
    elif curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 \
        "${RAW_BASE}/SHA256SUMS" -o "$INSTALLER_DIR/SHA256SUMS" 2>/dev/null; then
        expected_ui_sha=$(tr -d '\r' < "$INSTALLER_DIR/SHA256SUMS" | awk '$2 == "lib/ui.sh" || $2 == "./lib/ui.sh" {print tolower($1); exit}')
        actual_ui_sha=$(sha256sum "$INSTALLER_DIR/lib/ui.sh" | awk '{print tolower($1)}')
        if [[ -z "$expected_ui_sha" || "$actual_ui_sha" != "$expected_ui_sha" ]]; then
            echo "Error: SHA-256 verification failed for remote lib/ui.sh against published SHA256SUMS." >&2
            exit 1
        fi
    elif [[ "${SKYPORT_REQUIRE_CHECKSUMS:-0}" == "1" ]]; then
        echo "Error: SKYPORT_REQUIRE_CHECKSUMS=1 is set and no checksum was configured/published for lib/ui.sh." >&2
        exit 1
    fi
fi
# shellcheck source=lib/ui.sh
source "$INSTALLER_DIR/lib/ui.sh"

if [[ -n "$VERIFY_CHECKSUM" ]] && ! is_valid_sha256 "$VERIFY_CHECKSUM"; then
    error "Invalid --verify-checksum value: expected 64 hexadecimal SHA-256 characters."
    exit 1
fi

INSTALL_DIR="/var/www/skyport"
PANEL_USER="www-data"
PANEL_GROUP="www-data"
ADMIN_PASSWORD_DIR=""

cleanup_install() {
    cleanup_tmp
    if [[ -n "$ADMIN_PASSWORD_DIR" && -d "$ADMIN_PASSWORD_DIR" ]]; then
        rm -rf -- "$ADMIN_PASSWORD_DIR"
    fi
}
trap cleanup_install EXIT
trap 'abort_with_log "Installation failed unexpectedly at line $LINENO."' ERR

# ── Preflight ────────────────────────────────────────────────

banner "Panel Installer                                         "

check_root
check_os
check_disk_space 1000 "$INSTALL_DIR"
check_memory
PANEL_ARTIFACT=$(panel_release_artifact) || { error "Unsupported architecture: $(uname -m). Use x86_64 or aarch64."; exit 1; }
init_log "skyport-install"

echo ""

# ── Existing installation check ──────────────────────────────

if [[ -e "$INSTALL_DIR/skyport-panel" || -f "$INSTALL_DIR/artisan" ]]; then
    warn "An existing Skyport installation was found at $INSTALL_DIR."
    info "To keep its data and upgrade it, run update-panel.sh instead."
    echo ""
    if ask_yes_no "Remove it (including its database and files) and start fresh?" "n"; then
        systemctl disable --now skyport-panel skyport-queue skyport-ssr skyport-scheduler.service skyport-scheduler.timer 2>/dev/null || true
        rm -rf "$INSTALL_DIR"
        success "Removed existing installation."
    else
        error "Installation cancelled."
        exit 1
    fi
fi

# ── Release channel ──────────────────────────────────────────

step "Release channel"

CHANNEL_CHOICE=$(ask_choice "Which release channel?" "Stable (latest release, recommended)" "Bleeding edge (build main from source)")
if [[ "$CHANNEL_CHOICE" == "2" ]]; then
    CHANNEL="edge"
    warn "Bleeding edge builds the latest commit on main from source."
    warn "It may contain bugs, and building needs about 4 GB of memory and 10+ minutes."
    echo ""
    if ! ask_yes_no "Continue with bleeding edge?" "n"; then
        CHANNEL="stable"
    fi
else
    CHANNEL="stable"
fi
if [[ "$CHANNEL" == "edge" && -n "$VERIFY_CHECKSUM" ]]; then
    error "--verify-checksum applies to stable release tarballs, not bleeding-edge source builds."
    exit 1
fi

RELEASE_TAG=""
if [[ "$CHANNEL" == "stable" ]]; then
    RELEASE_TAG=$(latest_github_release "$PANEL_REPO")
    if [[ -z "$RELEASE_TAG" ]]; then
        error "Could not find the latest Skyport Panel release on GitHub."
        exit 1
    fi
    success "Channel: stable (${RELEASE_TAG})"
else
    success "Channel: bleeding edge"
fi

# ── Domain & SSL ─────────────────────────────────────────────

step "Web server configuration"

if ask_yes_no "Set up with a domain name (with SSL)?" "y"; then
    FQDN=$(ask "Domain name" "panel.example.com")
    while [[ -z "$FQDN" || "$FQDN" == "panel.example.com" ]] && ! ask_yes_no "Use 'panel.example.com' as the actual domain?" "n"; do
        FQDN=$(ask "Domain name")
    done
    while [[ ! "$FQDN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; do
        warn "Enter a domain name such as panel.example.com."
        FQDN=$(ask "Domain name")
    done
    APP_URL="https://${FQDN}"
    USE_SSL=true
    LISTEN_PORT=""
    info "Will configure Nginx + Let's Encrypt for $FQDN"
else
    LISTEN_PORT=$(ask "Port to listen on" "80")
    while ! [[ "$LISTEN_PORT" =~ ^[0-9]+$ ]] || [[ "$LISTEN_PORT" -lt 1 || "$LISTEN_PORT" -gt 65535 || "$LISTEN_PORT" -eq "$PANEL_PORT" ]]; do
        warn "Enter a number between 1 and 65535 (not ${PANEL_PORT}, which the panel itself uses)."
        LISTEN_PORT=$(ask "Port to listen on" "80")
    done
    rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true
    if ! check_port_available "$LISTEN_PORT"; then
        warn "Port $LISTEN_PORT is already in use."
        if ! ask_yes_no "Continue anyway?" "n"; then
            exit 1
        fi
    fi
    FQDN=""
    SERVER_IP=$(hostname -I | awk '{print $1}')
    if [[ "$LISTEN_PORT" == "80" ]]; then
        APP_URL="http://${SERVER_IP}"
    else
        APP_URL="http://${SERVER_IP}:${LISTEN_PORT}"
    fi
    USE_SSL=false
    info "Will configure Nginx on port $LISTEN_PORT"
fi

# ── Database ─────────────────────────────────────────────────

step "Database"

DB_CHOICE=$(ask_choice "Database engine" "SQLite (simple, no setup)" "MySQL / MariaDB (existing server)")
if [[ "$DB_CHOICE" == "2" ]]; then
    DB_CONNECTION="mysql"
    DB_HOST=$(ask "Database host" "127.0.0.1")
    DB_PORT=$(ask "Database port" "3306")
    DB_DATABASE=$(ask "Database name" "skyport")
    DB_USERNAME=$(ask "Database username" "skyport")
    DB_PASSWORD=$(ask_password "Database password")
    info "The connection is checked when the migrations run."
else
    DB_CONNECTION="sqlite"
    DB_HOST="" DB_PORT="" DB_DATABASE="" DB_USERNAME="" DB_PASSWORD=""
fi
success "Database: $DB_CONNECTION"

# ── Admin user ───────────────────────────────────────────────

step "Administrator account"

ADMIN_NAME=$(ask "Admin name" "Admin")
ADMIN_EMAIL=$(ask "Admin email" "admin@example.com")
while [[ ! "$ADMIN_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; do
    warn "Please enter a valid email address."
    ADMIN_EMAIL=$(ask "Admin email")
done
ADMIN_PASSWORD=$(ask_password "Admin password")
while [[ ${#ADMIN_PASSWORD} -lt 8 ]]; do
    warn "Password must be at least 8 characters."
    ADMIN_PASSWORD=$(ask_password "Admin password")
done
success "Admin: $ADMIN_EMAIL"

# ── Telemetry ────────────────────────────────────────────────

step "Telemetry"

info "Skyport can send anonymous telemetry to help improve the project."
info "This includes:"
info "  • A download/install count (counted once)"
info "  • Anonymised error types if the panel encounters issues"
info "No personal data, server details, or IP addresses are ever sent."
info "Telemetry is off unless you turn it on. You can change this later in"
info "the admin settings."
echo ""

if ask_yes_no "Enable anonymous telemetry?" "n"; then
    TELEMETRY_ENABLED=true
else
    TELEMETRY_ENABLED=false
fi
success "Telemetry: $(if $TELEMETRY_ENABLED; then echo 'enabled'; else echo 'disabled'; fi)"

# ── Confirm ──────────────────────────────────────────────────

step "Installation summary"

info "Channel:    ${CHANNEL}${RELEASE_TAG:+ (${RELEASE_TAG})}"
if $USE_SSL; then
    info "URL:        ${APP_URL} (with Let's Encrypt)"
else
    info "URL:        ${APP_URL}"
fi
info "Database:   ${DB_CONNECTION}"
info "Admin:      ${ADMIN_EMAIL}"
info "Telemetry:  $(if $TELEMETRY_ENABLED; then echo 'enabled'; else echo 'disabled'; fi)"
info "Install to: ${INSTALL_DIR}"
echo ""

if ! ask_yes_no "Begin installation?" "y"; then
    info "Installation cancelled."
    exit 0
fi

# ── System packages ──────────────────────────────────────────

step "Installing system dependencies"

run_step "Updating package lists" apt-get update -y

install_base_packages() {
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates gnupg2 tar unzip nginx sqlite3
}

run_step "Installing base packages" install_base_packages

# ── Download panel ───────────────────────────────────────────

step "Installing Skyport Panel"

download_panel() {
    rm -rf "$INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"
    if [[ "$CHANNEL" == "stable" ]]; then
        fetch_panel_release "$RELEASE_TAG" "$INSTALL_DIR" "$VERIFY_CHECKSUM"
    else
        build_panel_from_source "$INSTALL_DIR"
    fi
}

if [[ "$CHANNEL" == "stable" ]]; then
    run_step "Downloading ${RELEASE_TAG} (${PANEL_ARTIFACT})" download_panel || abort_with_log "Downloading the panel failed."
else
    run_step "Building the panel from source (this takes a while)" download_panel || abort_with_log "Building the panel failed."
fi

if [[ ! -x "$INSTALL_DIR/skyport-panel" ]]; then
    abort_with_log "Panel installation failed: skyport-panel binary not found."
fi

# ── Configure environment ────────────────────────────────────

step "Configuring application"

configure_env() {
    cd "$INSTALL_DIR"
    install -m 600 .env.example .env
    if [[ "$DB_CONNECTION" == "sqlite" ]]; then
        install -m 640 /dev/null database/database.sqlite
    fi
    set_panel_permissions "$INSTALL_DIR" "$PANEL_USER" "$PANEL_GROUP"

    panel_cmd "$INSTALL_DIR" "$PANEL_USER" key:generate --force --no-interaction

    local env_args=(--url="$APP_URL" --db-connection="$DB_CONNECTION")
    if [[ "$DB_CONNECTION" == "mysql" ]]; then
        # The password is written below, never passed on the command line.
        env_args+=(--db-host="$DB_HOST" --db-port="$DB_PORT" --db-database="$DB_DATABASE" --db-username="$DB_USERNAME")
    fi
    panel_cmd "$INSTALL_DIR" "$PANEL_USER" environment:setup "${env_args[@]}" --no-interaction
    if [[ "$DB_CONNECTION" == "mysql" ]]; then
        set_env_value .env DB_PASSWORD "$DB_PASSWORD"
    fi

    # Nginx on this machine is the only proxy in front of the panel.
    set_env_value .env TRUSTED_PROXIES "127.0.0.1,::1"
    chown "$PANEL_USER:$PANEL_GROUP" .env
    chmod 600 .env
}

run_step "Configuring environment" configure_env || abort_with_log "Configuring the environment failed."

run_migrations() {
    panel_cmd "$INSTALL_DIR" "$PANEL_USER" migrate --force --no-interaction
}

create_admin_user() {
    # Hand the password over in a private file, so it never shows up in the process list.
    ADMIN_PASSWORD_DIR=$(secure_mktemp_dir)
    chown "$PANEL_USER:$PANEL_GROUP" "$ADMIN_PASSWORD_DIR"
    (umask 077 && printf '%s\n' "$ADMIN_PASSWORD" > "$ADMIN_PASSWORD_DIR/password")
    chown "$PANEL_USER:$PANEL_GROUP" "$ADMIN_PASSWORD_DIR/password"
    panel_cmd "$INSTALL_DIR" "$PANEL_USER" user:create \
        --name="$ADMIN_NAME" --email="$ADMIN_EMAIL" \
        --password-file="$ADMIN_PASSWORD_DIR/password" --admin --no-interaction
    rm -rf -- "$ADMIN_PASSWORD_DIR"
    ADMIN_PASSWORD_DIR=""
}

run_step "Running database migrations" run_migrations || abort_with_log "Database migrations failed. Check your database configuration."
run_step "Creating admin user" create_admin_user || abort_with_log "Creating the admin user failed."
unset ADMIN_PASSWORD

send_install_telemetry() {
    if $TELEMETRY_ENABLED; then
        # Saved like the admin setting, so it can be turned off again in the panel. Never fatal:
        # panels before telemetry:set already had telemetry on by default.
        panel_cmd "$INSTALL_DIR" "$PANEL_USER" telemetry:set on --no-interaction || true
        panel_cmd "$INSTALL_DIR" "$PANEL_USER" telemetry:report --event=install --no-interaction || true
    fi
}

run_step "Reporting install" send_install_telemetry
run_step "Setting file permissions" set_panel_permissions "$INSTALL_DIR" "$PANEL_USER" "$PANEL_GROUP"

# ── SSL / Certbot ────────────────────────────────────────────

if $USE_SSL; then
    step "Setting up SSL"

    install_certbot() {
        DEBIAN_FRONTEND=noninteractive apt-get install -y certbot python3-certbot-nginx
    }

    obtain_certificate() {
        # Stop nginx briefly so certbot can bind to port 80.
        systemctl stop nginx 2>/dev/null || true
        certbot certonly --standalone -d "$FQDN" --non-interactive --agree-tos --register-unsafely-without-email
        systemctl start nginx 2>/dev/null || true
    }

    run_step "Installing Certbot" install_certbot
    run_step "Obtaining Let's Encrypt certificate" obtain_certificate || abort_with_log "Failed to obtain SSL certificate. Make sure $FQDN points to this server and port 80 is open."
fi

# ── Nginx ────────────────────────────────────────────────────

step "Configuring Nginx"

nginx_locations() {
    cat <<NGINX_CONF
    root ${INSTALL_DIR}/public;
    client_max_body_size 256m;

    # Built front-end assets have hashed names: serve them straight from disk.
    location /build/ {
        try_files \$uri =404;
        expires 1y;
        add_header Cache-Control "public, immutable";
        access_log off;
    }

    location / {
        proxy_pass http://127.0.0.1:${PANEL_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Port \$server_port;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
        proxy_read_timeout 300s;
    }
NGINX_CONF
}

configure_nginx() {
    if $USE_SSL; then
        {
            cat <<NGINX_CONF
server {
    listen 80;
    server_name ${FQDN};
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    server_name ${FQDN};

    ssl_certificate /etc/letsencrypt/live/${FQDN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${FQDN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

NGINX_CONF
            nginx_locations
            echo "}"
        } > /etc/nginx/sites-available/skyport.conf
    else
        {
            cat <<NGINX_CONF
server {
    listen ${LISTEN_PORT};
    server_name _;

NGINX_CONF
            nginx_locations
            echo "}"
        } > /etc/nginx/sites-available/skyport.conf
    fi

    rm -f /etc/nginx/sites-enabled/default
    ln -sf /etc/nginx/sites-available/skyport.conf /etc/nginx/sites-enabled/skyport.conf
    nginx -t
    systemctl restart nginx
}

run_step "Configuring Nginx" configure_nginx || abort_with_log "Nginx configuration failed."

# ── Systemd services ─────────────────────────────────────────

step "Starting Skyport"

start_services() {
    write_panel_services "$INSTALL_DIR" "$PANEL_USER" "$PANEL_GROUP"
    systemctl restart skyport-panel.service skyport-queue.service
    systemctl start skyport-scheduler.timer
    wait_for_panel && systemctl is-active --quiet skyport-queue.service
}

if run_step "Starting the panel, queue worker and scheduler" start_services; then
    success "Skyport Panel is running"
else
    warn "Check service startup with: systemctl status skyport-panel skyport-queue"
fi

# ── Done ─────────────────────────────────────────────────────

trap - ERR

step "Installation complete"

INSTALLED_VERSION=$(tr -d '\r\n' < "$INSTALL_DIR/VERSION" 2>/dev/null || echo "unknown")

echo ""
echo -e "  ${ORANGE}╭──────────────────────────────────────────────────────╮${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${WHITE}Skyport Panel ${INSTALLED_VERSION} is now running!${RESET}"
echo -e "  ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}URL:${RESET}   ${ORANGE_DARK}${APP_URL}${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Admin:${RESET} ${ORANGE_DARK}${ADMIN_EMAIL}${RESET}"
echo -e "  ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Services:${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}systemctl status skyport-panel${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}systemctl status skyport-queue${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}systemctl list-timers skyport-scheduler.timer${RESET}"
echo -e "  ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Log:${RESET} ${DIM}${LOG_FILE}${RESET}"
echo -e "  ${ORANGE}╰──────────────────────────────────────────────────────╯${RESET}"
echo ""
