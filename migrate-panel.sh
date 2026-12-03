#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
#  Pterodactyl → Skyport Panel Migration
# ──────────────────────────────────────────────────────────────

TMP_UI_DIR=""
TMP_WORK_DIR=""
SKYPORT_DIR="/var/www/skyport"
VERIFY_CHECKSUM="${SKYPORT_MIGRATE_SHA256:-}"
UI_CHECKSUM="${SKYPORT_UI_SHA256:-}"
EXTRA_ARGS=()

usage() {
    cat <<'EOF'
Usage: migrate-panel.sh [OPTIONS]

Options:
  --overwrite-existing-users     Overwrite colliding Skyport user accounts
  --verify-checksum <sha256>     Expected SHA-256 digest for lib/migrate-data.php
  --verify-ui-checksum <sha256>  Expected SHA-256 digest when remotely fetching lib/ui.sh
  -h, --help                     Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --overwrite-existing-users)
            EXTRA_ARGS+=("$1")
            shift
            ;;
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

cleanup() {
    rm -f "$SKYPORT_DIR/migrate-data.php" 2>/dev/null || true
    if [[ -n "$TMP_UI_DIR" && -d "$TMP_UI_DIR" ]]; then
        rm -rf "$TMP_UI_DIR"
    fi
    if [[ -n "$TMP_WORK_DIR" && -d "$TMP_WORK_DIR" ]]; then
        rm -rf "$TMP_WORK_DIR"
    fi
}

trap cleanup EXIT
trap 'abort_with_log "Migration failed at line $LINENO."' ERR

# ── Banner ───────────────────────────────────────────────────

banner "Pterodactyl → Skyport Migration                         "

check_root

echo ""
init_log "skyport-migrate"

# The import helper (lib/migrate-data.php) runs inside the PHP panel. Skyport Panel 1.0.0-alpha3
# and later are a Rust application with no PHP runtime, so it can't run against them yet.
if [[ -x /var/www/skyport/skyport-panel || ! -f /var/www/skyport/artisan ]]; then
    error "Pterodactyl migration is temporarily unavailable."
    info "Skyport Panel 1.0.0-alpha3 and later run on Rust, and the importer hasn't been ported yet."
    info "Your Pterodactyl panel was not touched. Follow https://github.com/skyportsh/installer for updates."
    exit 1
fi

# ── Detect Pterodactyl ───────────────────────────────────────

step "Detecting Pterodactyl installation"

PTERO_DIR=""
PTERO_ENV=""

for candidate in /var/www/pterodactyl /var/www/pelican /var/www/panel; do
    if [[ -f "$candidate/artisan" ]] && [[ -f "$candidate/.env" ]]; then
        PTERO_DIR="$candidate"
        PTERO_ENV="$candidate/.env"
        break
    fi
done

if [[ -z "$PTERO_DIR" ]]; then
    error "No Pterodactyl/Pelican installation found."
    info "Looked in /var/www/pterodactyl, /var/www/pelican, /var/www/panel"
    exit 1
fi

success "Found Pterodactyl at $PTERO_DIR"

# ── Read database config ─────────────────────────────────────

step "Reading database configuration"

read_env() {
    local key="$1" file="$2"
    (grep -m1 "^${key}=" "$file" 2>/dev/null || true) | cut -d= -f2- | tr -d '\r' | sed 's/^"\(.*\)"$/\1/' | sed "s/^'\(.*\)'$/\1/"
}

PTERO_DB_HOST=$(read_env "DB_HOST" "$PTERO_ENV")
PTERO_DB_PORT=$(read_env "DB_PORT" "$PTERO_ENV")
PTERO_DB_NAME=$(read_env "DB_DATABASE" "$PTERO_ENV")
PTERO_DB_USER=$(read_env "DB_USERNAME" "$PTERO_ENV")
PTERO_DB_PASS=$(read_env "DB_PASSWORD" "$PTERO_ENV")
PTERO_APP_KEY=$(read_env "APP_KEY" "$PTERO_ENV")
PTERO_APP_CIPHER=$(read_env "APP_CIPHER" "$PTERO_ENV")

PTERO_DB_HOST="${PTERO_DB_HOST:-127.0.0.1}"
PTERO_DB_PORT="${PTERO_DB_PORT:-3306}"
PTERO_APP_CIPHER="${PTERO_APP_CIPHER:-AES-256-CBC}"

info "Host: $PTERO_DB_HOST:$PTERO_DB_PORT"
info "Database: $PTERO_DB_NAME"
info "User: $PTERO_DB_USER"

# Test connection
if ! MYSQL_PWD="$PTERO_DB_PASS" mysql -u"$PTERO_DB_USER" -h"$PTERO_DB_HOST" -P"$PTERO_DB_PORT" "$PTERO_DB_NAME" -e "SELECT 1" >/dev/null 2>&1; then
    error "Cannot connect to Pterodactyl database."
    exit 1
fi

success "Database connection OK"

# ── Count records ────────────────────────────────────────────

ptero_query() {
    MYSQL_PWD="$PTERO_DB_PASS" mysql -u"$PTERO_DB_USER" -h"$PTERO_DB_HOST" -P"$PTERO_DB_PORT" "$PTERO_DB_NAME" -sN -e "$1" 2>/dev/null
}

USER_COUNT=$(ptero_query "SELECT COUNT(*) FROM users")
LOCATION_COUNT=$(ptero_query "SELECT COUNT(*) FROM locations")
NODE_COUNT=$(ptero_query "SELECT COUNT(*) FROM nodes")
EGG_COUNT=$(ptero_query "SELECT COUNT(*) FROM eggs")
ALLOC_COUNT=$(ptero_query "SELECT COUNT(*) FROM allocations")
SERVER_COUNT=$(ptero_query "SELECT COUNT(*) FROM servers")

step "Pterodactyl data summary"

info "Users:       $USER_COUNT"
info "Locations:   $LOCATION_COUNT"
info "Nodes:       $NODE_COUNT"
info "Eggs:        $EGG_COUNT (→ cargo)"
info "Allocations: $ALLOC_COUNT"
info "Servers:     $SERVER_COUNT"

# ── Check Skyport ─────────────────────────────────────────────

step "Checking Skyport installation"

if [[ ! -f "$SKYPORT_DIR/artisan" ]]; then
    error "Skyport panel not found at $SKYPORT_DIR."
    info "Install the Skyport panel first, then run this migration."
    exit 1
fi

success "Found Skyport at $SKYPORT_DIR"

# ── Confirm ──────────────────────────────────────────────────

step "Ready to migrate"

warn "This will import Pterodactyl data into your Skyport panel."
warn "Existing Skyport users with different credentials will be skipped (not overwritten) to prevent account takeover."
warn "User passwords and TOTP 2FA secrets are preserved — accounts whose 2FA cannot be decrypted are locked."
echo ""

if ! ask_yes_no "Continue with migration?" "y"; then
    info "Migration cancelled."
    exit 0
fi

# ── Copy PHP migration helper ────────────────────────────────

step "Running migration"

MIGRATE_PHP="$SCRIPT_DIR/lib/migrate-data.php"
if [[ -f "$MIGRATE_PHP" ]]; then
    if [[ -n "$VERIFY_CHECKSUM" ]]; then
        verify_sha256 "$MIGRATE_PHP" "$VERIFY_CHECKSUM" "lib/migrate-data.php"
    fi
else
    TMP_WORK_DIR=$(secure_mktemp_dir)
    MIGRATE_PHP="${TMP_WORK_DIR}/migrate-data.php"
    curl_https "https://raw.githubusercontent.com/skyportsh/installer/main/lib/migrate-data.php" -o "$MIGRATE_PHP"
    verify_remote_bootstrap_sha256 "$MIGRATE_PHP" "lib/migrate-data.php" "$VERIFY_CHECKSUM"
fi
install -m 0640 "$MIGRATE_PHP" "$SKYPORT_DIR/migrate-data.php"

# Run the PHP migration
cd "$SKYPORT_DIR"
MIGRATION_OUTPUT=$(PTERO_DB_PASS="$PTERO_DB_PASS" PTERO_APP_KEY="$PTERO_APP_KEY" PTERO_APP_CIPHER="$PTERO_APP_CIPHER" php migrate-data.php ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} "$PTERO_DB_HOST" "$PTERO_DB_PORT" "$PTERO_DB_NAME" "$PTERO_DB_USER" 2>> "$LOG_FILE")

extract_metric() {
    local key="$1"
    (printf '%s\n' "$MIGRATION_OUTPUT" | grep -m1 "^${key}=" || true) | cut -d= -f2
}

# Parse results
MIGRATED_USERS=$(extract_metric "users")
OVERWRITTEN_USERS=$(extract_metric "users_overwritten")
MIGRATED_2FA=$(extract_metric "users_2fa_migrated")
LOCKED_2FA=$(extract_metric "users_2fa_locked")
CONFLICTED_USERS=$(extract_metric "users_conflicted")
MIGRATED_LOCATIONS=$(extract_metric "locations")
MIGRATED_NODES=$(extract_metric "nodes")
MIGRATED_EGGS=$(extract_metric "cargo")
MIGRATED_ALLOCS=$(extract_metric "allocations")
MIGRATED_SERVERS=$(extract_metric "servers")
SKIPPED_SERVERS=$(extract_metric "servers_skipped")

success "Users:       ${MIGRATED_USERS:-0}"
if [[ "${OVERWRITTEN_USERS:-0}" -gt 0 ]]; then
    warn "Overwritten: ${OVERWRITTEN_USERS}"
fi
success "2FA kept:    ${MIGRATED_2FA:-0}"
success "Locations:   ${MIGRATED_LOCATIONS:-0}"
success "Nodes:       ${MIGRATED_NODES:-0}"
success "Cargo:       ${MIGRATED_EGGS:-0}"
success "Allocations: ${MIGRATED_ALLOCS:-0}"
success "Servers:     ${MIGRATED_SERVERS:-0}"

if [[ "${CONFLICTED_USERS:-0}" -gt 0 ]]; then
    warn "Skipped ${CONFLICTED_USERS} colliding user(s) and ${SKIPPED_SERVERS:-0} server(s) — existing Skyport accounts had different credentials. See $LOG_FILE."
elif [[ "${SKIPPED_SERVERS:-0}" -gt 0 ]]; then
    warn "Skipped ${SKIPPED_SERVERS} server(s) due to missing mappings or errors. See $LOG_FILE."
fi

if [[ "${LOCKED_2FA:-0}" -gt 0 ]]; then
    warn "Locked ${LOCKED_2FA} user(s) whose Pterodactyl 2FA secrets could not be decrypted (suspended + password invalidated). See $LOG_FILE."
fi

# Cleanup
rm -f "$SKYPORT_DIR/migrate-data.php"

# Fix permissions
chown -R www-data:www-data "$SKYPORT_DIR/database" 2>/dev/null || true

# ── Done ─────────────────────────────────────────────────────

trap - ERR

step "Migration complete"

echo ""
echo -e "  ${ORANGE}╭──────────────────────────────────────────────────────╮${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${WHITE}Migration finished!${RESET}                                ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Next steps:${RESET}                                         ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}1. Enroll skyportd on each node${RESET}                ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}2. Migrate server volumes from Wings${RESET}           ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}3. Users can log in with existing passwords${RESET}    ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Log:${RESET} ${DIM}${LOG_FILE}${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}╰──────────────────────────────────────────────────────╯${RESET}"
echo ""
