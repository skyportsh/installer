#!/usr/bin/env bash
set -euo pipefail

# â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
#  Skyport Panel Installer
# â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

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

trap 'abort_with_log "Installation failed unexpectedly at line $LINENO."' ERR

# â”€â”€ Preflight â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

banner "Panel Installer                                         "

check_root
check_os
check_disk_space 2000 "$INSTALL_DIR"
check_memory

echo ""
        local tmp_dir installer_file expected_sig actual_sig
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        installer_file="${tmp_dir}/composer-setup.php"

        expected_sig=$(curl_https https://composer.github.io/installer.sig)
        if [[ ! "$expected_sig" =~ ^[0-9a-fA-F]{96}$ ]]; then
            echo "Composer installer signature from composer.github.io is missing or malformed." >&2
            exit 1
        fi
        curl_https https://getcomposer.org/installer -o "$installer_file"
        actual_sig=$(php -r "echo hash_file('sha384', \$argv[1]);" "$installer_file")
        if [[ "${expected_sig,,}" != "${actual_sig,,}" ]]; then
            echo "Composer installer SHA-384 signature mismatch (expected ${expected_sig,,}, got ${actual_sig,,})." >&2
            exit 1
        fi
        php "$installer_file" --install-dir=/usr/local/bin --filename=composer

# â”€â”€ Existing installation check â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

if [[ -f "$INSTALL_DIR/artisan" ]]; then
    warn "An existing Skyport installation was found at $INSTALL_DIR."
    echo ""
    if ask_yes_no "Remove it and start fresh?" "n"; then
        systemctl stop skyport-panel skyport-queue skyport-ssr 2>/dev/null || true
        rm -rf "$INSTALL_DIR"
        success "Removed existing installation."
    else
        error "Installation cancelled. Remove $INSTALL_DIR first or choose a different path."
        exit 1
    fi
fi

# â”€â”€ Release channel â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Release channel"

CHANNEL_CHOICE=$(ask_choice "Which release channel?" "Stable (latest release â€” recommended)" "Bleeding edge (main branch)")
if [[ "$CHANNEL_CHOICE" == "2" ]]; then
    CHANNEL="edge"
    warn "Bleeding edge uses the latest commit on main."
    warn "This may contain bugs or incomplete features."
    echo ""
    if ! ask_yes_no "Continue with bleeding edge?" "n"; then
        CHANNEL="stable"
    fi
else
    CHANNEL="stable"
fi
if [[ "$CHANNEL" == "edge" && -n "$VERIFY_CHECKSUM" ]]; then
    error "--verify-checksum applies to stable release tarballs, not bleeding-edge git clones."
    exit 1
fi
success "Channel: $CHANNEL"

# â”€â”€ Domain & SSL â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Web server configuration"

if ask_yes_no "Set up with a domain name (with SSL)?" "y"; then
    FQDN=$(ask "Domain name" "panel.example.com")
    while [[ -z "$FQDN" || "$FQDN" == "panel.example.com" ]] && ! ask_yes_no "Use 'panel.example.com' as the actual domain?" "n"; do
        FQDN=$(ask "Domain name")
    done
    APP_URL="https://${FQDN}"
    USE_SSL=true
    LISTEN_PORT=""
    info "Will configure Nginx + Let's Encrypt for $FQDN"
else
    LISTEN_PORT=$(ask "Port to listen on" "80")
    # Validate port
    while ! [[ "$LISTEN_PORT" =~ ^[0-9]+$ ]] || [[ "$LISTEN_PORT" -lt 1 || "$LISTEN_PORT" -gt 65535 ]]; do
        warn "Invalid port. Enter a number between 1 and 65535."
        LISTEN_PORT=$(ask "Port to listen on" "80")
    done
    # Remove default nginx site if present so it doesn't interfere with port check
    rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true
    if ! check_port_available "$LISTEN_PORT"; then
        warn "Port $LISTEN_PORT is already in use."
        if ! ask_yes_no "Continue anyway?" "n"; then
            LISTEN_PORT=$(ask "Port to listen on" "80")
        fi
    fi
    FQDN=""
    APP_URL="http://$(hostname -I | awk '{print $1}'):${LISTEN_PORT}"
    USE_SSL=false
    info "Will configure Nginx on port $LISTEN_PORT"
fi

# â”€â”€ Database â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Database"

DB_CHOICE=$(ask_choice "Database engine" "SQLite (simple, no setup)" "MySQL / MariaDB (existing server)")
if [[ "$DB_CHOICE" == "2" ]]; then
    DB_CONNECTION="mysql"
    DB_HOST=$(ask "Database host" "127.0.0.1")
    DB_PORT=$(ask "Database port" "3306")
    DB_DATABASE=$(ask "Database name" "skyport")
    DB_USERNAME=$(ask "Database username" "skyport")
    DB_PASSWORD=$(ask_password "Database password")

    # Test connection if PHP is available
    if check_command php; then
        info "Testing database connection..."
        if DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_DATABASE="$DB_DATABASE" DB_USERNAME="$DB_USERNAME" DB_TEST_PASS="$DB_PASSWORD" php -r '
            $pass = getenv("DB_TEST_PASS");
            $dsn = "mysql:host=" . getenv("DB_HOST") . ";port=" . getenv("DB_PORT") . ";dbname=" . getenv("DB_DATABASE");
            try {
                new PDO($dsn, getenv("DB_USERNAME"), $pass);
                echo "ok";
            } catch (Exception $e) {
                echo "fail: " . $e->getMessage();
                exit(1);
            }
        ' 2>/dev/null; then
            success "Database connection successful"
        else
            warn "Could not connect to the database."
            warn "The installer will continue, but migrations may fail."
            if ! ask_yes_no "Continue anyway?" "y"; then
                exit 1
            fi
        fi
    fi
else
    DB_CONNECTION="sqlite"
    DB_HOST="" DB_PORT="" DB_DATABASE="" DB_USERNAME="" DB_PASSWORD=""
fi
success "Database: $DB_CONNECTION"

# â”€â”€ Admin user â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Administrator account"

ADMIN_NAME=$(ask "Admin name" "Admin")
ADMIN_EMAIL=$(ask "Admin email" "admin@example.com")
while [[ ! "$ADMIN_EMAIL" =~ ^[^@]+@[^@]+\.[^@]+$ ]]; do
    warn "Please enter a valid email address."
    ADMIN_EMAIL=$(ask "Admin email")
done
ADMIN_PASSWORD=$(ask_password "Admin password")
while [[ ${#ADMIN_PASSWORD} -lt 8 ]]; do
    warn "Password must be at least 8 characters."
    ADMIN_PASSWORD=$(ask_password "Admin password")
done
success "Admin: $ADMIN_EMAIL"

# â”€â”€ Telemetry â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Telemetry"

info "Skyport can send anonymous telemetry to help improve the project."
info "This includes:"
info "  â€¢ A download/install count (counted once)"
info "  â€¢ Anonymised error types if the panel encounters issues"
info "No personal data, server details, or IP addresses are ever sent."
echo ""

if ask_yes_no "Enable anonymous telemetry?" "y"; then
    TELEMETRY_ENABLED=true
else
    TELEMETRY_ENABLED=false
fi
success "Telemetry: $(if $TELEMETRY_ENABLED; then echo 'enabled'; else echo 'disabled'; fi)"

# â”€â”€ Confirm â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Installation summary"

info "Channel:    ${CHANNEL}"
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

# â”€â”€ System packages â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Installing system dependencies"

run_step "Updating package lists" apt-get update -y

install_base_packages() {
    local packages=(curl gnupg2 ca-certificates lsb-release unzip git nginx)
    # Only add apt-transport-https on older systems
    if [[ ! -f /usr/share/doc/apt/changelog.gz ]] || dpkg --compare-versions "$(dpkg -s apt 2>/dev/null | grep ^Version | awk '{print $2}')" lt "2.0"; then
        packages+=(apt-transport-https)
    fi
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
}

run_step "Installing base packages" install_base_packages

install_php_packages() {
    # shellcheck source=/dev/null
    source /etc/os-release

    if [[ "$ID" == "ubuntu" ]]; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y software-properties-common
        add-apt-repository -y ppa:ondrej/php
    else
        install_verified_gpg_keyring "https://packages.sury.org/php/apt.gpg" "/usr/share/keyrings/sury-php.gpg" "Sury PHP APT"
        local codename
        codename=$(lsb_release -sc)
        if ! curl_https --head "https://packages.sury.org/php/dists/${codename}/Release" >/dev/null 2>&1; then
            codename="bookworm"
        fi
        echo "deb [signed-by=/usr/share/keyrings/sury-php.gpg] https://packages.sury.org/php/ ${codename} main" > /etc/apt/sources.list.d/sury-php.list
    fi

    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        php8.4-cli php8.4-common php8.4-curl php8.4-mbstring \
        php8.4-xml php8.4-zip php8.4-bcmath php8.4-sqlite3 \
        php8.4-mysql php8.4-swoole php8.4-readline php8.4-gd php8.4-intl
}

run_step "Installing PHP 8.4 + Swoole" install_php_packages

# Verify PHP installed correctly
if ! php -v >> "$LOG_FILE" 2>&1; then
    abort_with_log "PHP 8.4 installation failed."
fi

# â”€â”€ Composer â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

install_composer() {
    if check_command composer; then return 0; fi
    (
        local tmp_dir installer_file expected_sig actual_sig
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        installer_file="${tmp_dir}/composer-setup.php"

        expected_sig=$(curl_https https://composer.github.io/installer.sig)
        if [[ ! "$expected_sig" =~ ^[0-9a-fA-F]{96}$ ]]; then
            echo "Composer installer signature from composer.github.io is missing or malformed." >&2
            exit 1
        fi
        curl_https https://getcomposer.org/installer -o "$installer_file"
        actual_sig=$(php -r "echo hash_file('sha384', \$argv[1]);" "$installer_file")
        if [[ "${expected_sig,,}" != "${actual_sig,,}" ]]; then
            echo "Composer installer SHA-384 signature mismatch (expected ${expected_sig,,}, got ${actual_sig,,})." >&2
            exit 1
        fi
        php "$installer_file" --install-dir=/usr/local/bin --filename=composer
    )
}

run_step "Installing Composer" install_composer

# â”€â”€ Bun â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

install_bun() {
    if check_command bun; then return 0; fi
    # NOTE: https://bun.sh/install does not publish a standalone .sha256 sidecar.
    # Instead of piping `curl | bash`, download the official GitHub release archive
    # from oven-sh/bun and verify it against the release's SHASUMS256.txt manifest.
    local bun_tag bun_arch bun_asset
    bun_tag=$(latest_github_release "oven-sh/bun")
    if [[ -z "$bun_tag" ]]; then
        echo "Failed to resolve latest oven-sh/bun release tag from GitHub API." >&2
        return 1
    fi

    bun_arch=$(uname -m)
    case "$bun_arch" in
        x86_64)
            if grep -qiw avx2 /proc/cpuinfo 2>/dev/null; then
                bun_asset="bun-linux-x64.zip"
            else
                bun_asset="bun-linux-x64-baseline.zip"
            fi
            ;;
        aarch64|arm64)
            bun_asset="bun-linux-aarch64.zip"
            ;;
        *)
            echo "Unsupported architecture for Bun: ${bun_arch}" >&2
            return 1
            ;;
    esac

    (
        local tmp_dir base_url zip_file sums_file extract_dir bun_bin
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        base_url="https://github.com/oven-sh/bun/releases/download/${bun_tag}"
        zip_file="${tmp_dir}/${bun_asset}"
        sums_file="${tmp_dir}/SHASUMS256.txt"
        extract_dir="${tmp_dir}/extract"

        curl_https "${base_url}/${bun_asset}" -o "$zip_file"
        curl_https "${base_url}/SHASUMS256.txt" -o "$sums_file"
        verify_sha256_from_sums "$zip_file" "$sums_file" "$bun_asset" "Bun ${bun_tag} (${bun_asset})"

        mkdir -p "$extract_dir"
        unzip -q -o "$zip_file" -d "$extract_dir"
        bun_bin="${extract_dir}/${bun_asset%.zip}/bun"
        if [[ ! -f "$bun_bin" ]]; then
            echo "Extracted Bun binary not found at ${bun_bin}." >&2
            exit 1
        fi

        install -d -m 0755 "$HOME/.bun/bin" /usr/local/bin
        install -m 0755 "$bun_bin" "$HOME/.bun/bin/bun"
        ln -sf "$HOME/.bun/bin/bun" "$HOME/.bun/bin/bunx"
        ln -sf "$HOME/.bun/bin/bun" /usr/local/bin/bun
        ln -sf "$HOME/.bun/bin/bun" /usr/local/bin/bunx
    )
}

run_step "Installing Bun" install_bun
export PATH="/usr/local/bin:$HOME/.bun/bin:$PATH"

if ! check_command bun; then
    abort_with_log "Bun installation failed."
fi

# â”€â”€ Node.js (for SSR) â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

install_node() {
    local need_install=true
    if check_command node; then
        local current_major
        current_major=$(node -v 2>/dev/null | grep -oP '^v\K\d+' || echo "0")
        if [[ "$current_major" -ge 22 ]]; then
            need_install=false
        else
            echo "Node.js v${current_major} is too old, upgrading to v22..." >> "$LOG_FILE"
        fi
    fi
    if $need_install; then
        # Configure NodeSource's signed APT keyring directly instead of piping setup_22.x to bash.
        install_verified_gpg_keyring "https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key" "/etc/apt/keyrings/nodesource.gpg" "NodeSource APT"
        echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
            > /etc/apt/sources.list.d/nodesource.list
        cat > /etc/apt/preferences.d/nodesource <<'PIN'
Package: nodejs
Pin: origin deb.nodesource.com
Pin-Priority: 1001
PIN
        apt-get update -y
        DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
    fi
}

info "Configuring NodeSource signed APT repository for Node.js 22..."
run_step "Installing Node.js (SSR runtime)" install_node

# â”€â”€ Download panel â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Downloading Skyport Panel"

download_panel() {
    [[ -d "$INSTALL_DIR" ]] && rm -rf "$INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"

    if [[ "$CHANNEL" == "stable" ]]; then
        local tag
        tag=$(latest_github_release "skyportsh/panel")
        if [[ -n "$tag" ]]; then
            (
                local tmp_dir tmp_tar
                tmp_dir=$(secure_mktemp_dir)
                trap 'rm -rf -- "$tmp_dir"' EXIT
                tmp_tar="${tmp_dir}/panel-${tag}.tar.gz"
                download_and_verify_github_tarball "skyportsh/panel" "$tag" "$tmp_tar" "$VERIFY_CHECKSUM" "Skyport Panel ${tag}"
                tar -xzf "$tmp_tar" --strip-components=1 -C "$INSTALL_DIR"
            )
            return 0
        elif [[ -n "$VERIFY_CHECKSUM" ]]; then
            echo "ABORT: No stable release found for skyportsh/panel while --verify-checksum was requested." >&2
            return 1
        fi
    fi
    # Edge channel or no stable release â€” clone main over TLS
    git clone --depth 1 https://github.com/skyportsh/panel.git "$INSTALL_DIR"
}

run_step "Downloading panel ($CHANNEL)" download_panel

if [[ ! -f "$INSTALL_DIR/artisan" ]]; then
    abort_with_log "Panel download failed â€” artisan file not found."
fi

# â”€â”€ Install dependencies â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Installing application dependencies"

install_php_deps() {
    cd "$INSTALL_DIR"
    COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --no-interaction --optimize-autoloader --no-progress
}

install_js_deps() {
    cd "$INSTALL_DIR"
    bun install --frozen-lockfile 2>/dev/null || bun install
}

run_step "Installing PHP dependencies" install_php_deps
run_step "Installing JS dependencies" install_js_deps

# â”€â”€ Configure environment â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Configuring application"

configure_env() {
    cd "$INSTALL_DIR"

    install -m 600 .env.example .env
    chmod 600 .env
    php artisan key:generate --no-interaction --force

    local env_args=(--url="$APP_URL" --db-connection="$DB_CONNECTION")
    if [[ "$DB_CONNECTION" == "mysql" ]]; then
        env_args+=(
            --db-host="$DB_HOST" --db-port="$DB_PORT"
            --db-database="$DB_DATABASE" --db-username="$DB_USERNAME"
            --db-password="$DB_PASSWORD"
        )
    fi

    php artisan environment:setup "${env_args[@]}" --no-interaction

    if [[ "$DB_CONNECTION" == "sqlite" ]]; then
        if ! check_command sqlite3; then
            DEBIAN_FRONTEND=noninteractive apt-get install -y sqlite3
        fi
        touch database/database.sqlite
    fi

    # Ensure trailing newline
    sed -i -e '$a\' .env

    # Octane server
    if grep -q "^OCTANE_SERVER=" .env; then
        sed -i "s/^OCTANE_SERVER=.*/OCTANE_SERVER=swoole/" .env
    else
        echo "OCTANE_SERVER=swoole" >> .env
    fi

    # Reverse proxy trust
    echo "TRUSTED_PROXIES=*" >> .env

    # ASSET_URL ensures assets use the correct public URL
    echo "ASSET_URL=${APP_URL}" >> .env

    chmod 600 .env
}

run_step "Configuring environment" configure_env

# â”€â”€ Database & Assets â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

run_migrations() {
    cd "$INSTALL_DIR"
    php artisan migrate --force --no-interaction
}

generate_wayfinder() {
    cd "$INSTALL_DIR"
    php artisan wayfinder:generate --with-form --no-interaction
}

build_assets() {
    cd "$INSTALL_DIR"
    bun run build:ssr
}

create_admin_user() {
    cd "$INSTALL_DIR"
    php artisan user:create \
        --name="$ADMIN_NAME" --email="$ADMIN_EMAIL" \
        --password="$ADMIN_PASSWORD" --admin --no-interaction
}

run_step "Running database migrations" run_migrations || abort_with_log "Database migrations failed. Check your database configuration."
run_step "Generating route bindings" generate_wayfinder
run_step "Building frontend assets (this takes a minute)" build_assets || abort_with_log "Asset build failed."
run_step "Creating admin user" create_admin_user

# â”€â”€ Telemetry seed â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

configure_telemetry() {
    cd "$INSTALL_DIR"
    if $TELEMETRY_ENABLED; then
        php artisan tinker --no-interaction --execute "
            \App\Models\AppSetting::updateOrCreate(
                ['key' => 'telemetry_enabled'],
                ['value' => '1']
            );
            echo 'Telemetry enabled.';
        "
    else
        php artisan tinker --no-interaction --execute "
            \App\Models\AppSetting::updateOrCreate(
                ['key' => 'telemetry_enabled'],
                ['value' => '0']
            );
            echo 'Telemetry disabled.';
        "
    fi
}

run_step "Configuring telemetry" configure_telemetry

send_install_telemetry() {
    cd "$INSTALL_DIR"
    if $TELEMETRY_ENABLED; then
        php artisan telemetry:report --event=install --no-interaction 2>/dev/null || true
    fi
}

run_step "Reporting install" send_install_telemetry

# â”€â”€ Permissions â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

set_permissions() {
    cd "$INSTALL_DIR"
    chown -R "$PANEL_USER:$PANEL_GROUP" .
    if [[ -f .env ]]; then
        chown "$PANEL_USER:$PANEL_GROUP" .env
        chmod 600 .env
    fi
    find storage bootstrap/cache -type d -exec chmod 755 {} +
    find storage bootstrap/cache -type f -exec chmod 644 {} +
    if [[ "$DB_CONNECTION" == "sqlite" && -f database/database.sqlite ]]; then
        chown "$PANEL_USER:$PANEL_GROUP" database/database.sqlite
        chmod 664 database/database.sqlite
        chown "$PANEL_USER:$PANEL_GROUP" database
        chmod 775 database
    fi
}

run_step "Setting file permissions" set_permissions

# â”€â”€ SSL / Certbot â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

if $USE_SSL; then
    step "Setting up SSL"

    install_certbot() {
        DEBIAN_FRONTEND=noninteractive apt-get install -y certbot python3-certbot-nginx
    }

    obtain_certificate() {
        # Stop nginx briefly so certbot can bind to 80
        systemctl stop nginx 2>/dev/null || true
        certbot certonly --standalone -d "$FQDN" --non-interactive --agree-tos --register-unsafely-without-email
        systemctl start nginx 2>/dev/null || true
    }

    run_step "Installing Certbot" install_certbot
    run_step "Obtaining Let's Encrypt certificate" obtain_certificate || abort_with_log "Failed to obtain SSL certificate. Make sure $FQDN points to this server and port 80 is open."
fi

# â”€â”€ Nginx â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Configuring Nginx"

configure_nginx() {
    local octane_port=8000

    if $USE_SSL; then
        cat > /etc/nginx/sites-available/skyport.conf <<NGINX_CONF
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

    root ${INSTALL_DIR}/public;
    client_max_body_size 256m;

    location / {
        proxy_pass http://127.0.0.1:${octane_port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
    }
}
NGINX_CONF
    else
        cat > /etc/nginx/sites-available/skyport.conf <<NGINX_CONF
server {
    listen ${LISTEN_PORT};
    server_name _;

    root ${INSTALL_DIR}/public;
    client_max_body_size 256m;

    location / {
        proxy_pass http://127.0.0.1:${octane_port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
    }
}
NGINX_CONF
    fi

    rm -f /etc/nginx/sites-enabled/default
    ln -sf /etc/nginx/sites-available/skyport.conf /etc/nginx/sites-enabled/skyport.conf
    nginx -t
    systemctl restart nginx
}

run_step "Configuring Nginx" configure_nginx || abort_with_log "Nginx configuration failed."

# â”€â”€ Systemd services â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

step "Creating systemd services"

create_services() {
    cat > /etc/systemd/system/skyport-panel.service <<SERVICE
[Unit]
Description=Skyport Panel (Octane)
After=network.target

[Service]
User=${PANEL_USER}
Group=${PANEL_GROUP}
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/php artisan octane:start --server=swoole --host=127.0.0.1 --port=8000
ExecReload=/usr/bin/php artisan octane:reload
Restart=always
RestartSec=5
StartLimitBurst=5
StartLimitIntervalSec=60

[Install]
WantedBy=multi-user.target
SERVICE

    cat > /etc/systemd/system/skyport-queue.service <<SERVICE
[Unit]
Description=Skyport Queue Worker
After=network.target skyport-panel.service

[Service]
User=${PANEL_USER}
Group=${PANEL_GROUP}
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/php artisan queue:work --tries=3 --timeout=60
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICE

    cat > /etc/systemd/system/skyport-ssr.service <<SERVICE
[Unit]
Description=Skyport Inertia SSR
After=network.target

[Service]
User=${PANEL_USER}
Group=${PANEL_GROUP}
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/php artisan inertia:start-ssr
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICE

    cat > /etc/systemd/system/skyport-scheduler.service <<SERVICE
[Unit]
Description=Skyport Laravel Scheduler
After=network.target skyport-panel.service

[Service]
User=${PANEL_USER}
Group=${PANEL_GROUP}
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/php artisan schedule:work
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICE

    systemctl daemon-reload
    systemctl enable skyport-panel skyport-queue skyport-ssr skyport-scheduler
    systemctl restart skyport-panel skyport-queue skyport-ssr skyport-scheduler
}

run_step "Creating and starting services" create_services

# Wait for services to stabilize
sleep 3

# Verify services
FAILED_SERVICES=""
for svc in skyport-panel skyport-queue skyport-ssr skyport-scheduler; do
    if ! systemctl is-active --quiet "$svc"; then
        FAILED_SERVICES="$FAILED_SERVICES $svc"
    fi
done

if [[ -n "$FAILED_SERVICES" ]]; then
    warn "Some services may still be starting:$FAILED_SERVICES"
    info "Check with: systemctl status <service>"
else
    success "All services are running"
fi

# â”€â”€ Done â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

trap - ERR

step "Installation complete"

echo ""
echo -e "  ${ORANGE}â•­â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â•®${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}                                                      ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}   ${WHITE}Skyport Panel is now running!${RESET}                      ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}                                                      ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}   ${GRAY}URL:${RESET}   ${ORANGE_DARK}${APP_URL}${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}   ${GRAY}Admin:${RESET} ${ORANGE_DARK}${ADMIN_EMAIL}${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}                                                      ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}   ${GRAY}Services:${RESET}                                          ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}     ${DIM}systemctl status skyport-panel${RESET}                 ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}     ${DIM}systemctl status skyport-queue${RESET}                 ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}     ${DIM}systemctl status skyport-ssr${RESET}                   ${ORANGE}â”‚${RESET}
  ${ORANGE}â”‚${RESET}     ${DIM}systemctl status skyport-scheduler${RESET}             ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}                                                      ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}   ${GRAY}Logs:${RESET} ${DIM}${LOG_FILE}${RESET}"
echo -e "  ${ORANGE}â”‚${RESET}                                                      ${ORANGE}â”‚${RESET}"
echo -e "  ${ORANGE}â•°â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â•¯${RESET}"
echo ""
