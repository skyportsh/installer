#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
#  Skyport Panel Updater
#  Updates a Rust panel, or upgrades a PHP panel (with artisan) to the Rust panel, in place.
# ──────────────────────────────────────────────────────────────

TMP_UI_DIR=""
STAGE=""
SWAPPED=false
BACKUP_SUBDIR=""
VERIFY_CHECKSUM="${SKYPORT_PANEL_SHA256:-}"
UI_CHECKSUM="${SKYPORT_UI_SHA256:-}"

INSTALL_DIR="/var/www/skyport"
NEW_DIR="${INSTALL_DIR}.new"
PREVIOUS_DIR="${INSTALL_DIR}.previous"
PANEL_USER="www-data"
PANEL_GROUP="www-data"


usage() {
    cat <<'EOF'
Usage: update-panel.sh [OPTIONS]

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

# ── Helpers ──────────────────────────────────────────────────

read_env() {
    local key="$1" line
    line=$(grep -m1 "^${key}=" "$INSTALL_DIR/.env" 2>/dev/null || true)
    line="${line#*=}"
    line="${line%$'\r'}"
    line="${line#\"}"
    line="${line%\"}"
    line="${line#\'}"
    line="${line%\'}"
    echo "$line"
}

# The installed version: VERSION for the Rust panel, composer.json for the PHP panel.
installed_version() {
    local dir="$1"
    if [[ -f "$dir/VERSION" ]]; then
        tr -d '\r\n' < "$dir/VERSION"
    elif [[ -f "$dir/composer.json" ]]; then
        sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$dir/composer.json" | head -n 1
    else
        echo "unknown"
    fi
}

stop_panel_services() {
    systemctl stop skyport-scheduler.timer skyport-scheduler.service skyport-panel.service \
        skyport-queue.service skyport-ssr.service 2>/dev/null || true
}

start_previous_services() {
    local unit
    for unit in skyport-panel.service skyport-queue.service skyport-ssr.service skyport-scheduler.service skyport-scheduler.timer; do
        if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
            systemctl start "$unit" 2>/dev/null || true
        fi
    done
}

# Move the install's data (.env, SQLite files, storage/) from one panel directory to another.
# Only moves what the source has and the destination lacks, so it can be rerun to roll back.
move_panel_data() {
    local from="$1" to="$2" file
    if [[ -f "$from/.env" ]]; then
        mv -f "$from/.env" "$to/.env"
    fi
    mkdir -p "$to/database"
    shopt -s nullglob
    for file in "$from"/database/*.sqlite "$from"/database/*.sqlite-wal "$from"/database/*.sqlite-shm "$from"/database/*.sqlite-journal; do
        mv -f "$file" "$to/database/"
    done
    shopt -u nullglob
    if [[ -d "$from/storage" ]]; then
        if [[ -d "$to/storage" ]]; then
            rm -rf "$to/storage.release"
            mv "$to/storage" "$to/storage.release"
        fi
        mv "$from/storage" "$to/storage"
    fi
}

# Bring the release's storage skeleton and bundled themes into the moved storage/.
merge_release_storage() {
    local dir="$1"
    [[ -d "$dir/storage.release" ]] || return 0
    cp -Rn "$dir/storage.release/." "$dir/storage/"
    if [[ -d "$dir/storage.release/themes" ]]; then
        mkdir -p "$dir/storage/themes"
        cp -R "$dir/storage.release/themes/." "$dir/storage/themes/"
    fi
    rm -rf "$dir/storage.release"
}

# Put the previous version back in place, with its data, and start it again.
rollback_swap() {
    stop_panel_services
    if [[ "$SWAPPED" == true && -d "$PREVIOUS_DIR" ]]; then
        move_panel_data "$INSTALL_DIR" "$PREVIOUS_DIR"
        rm -rf "${INSTALL_DIR}.failed"
        mv "$INSTALL_DIR" "${INSTALL_DIR}.failed"
        mv "$PREVIOUS_DIR" "$INSTALL_DIR"
        rm -rf "$INSTALL_DIR/storage.release"
        SWAPPED=false
    fi
    start_previous_services
}

on_exit() {
    local status=$?
    trap - EXIT ERR

    if [[ -n "$TMP_UI_DIR" && -d "$TMP_UI_DIR" ]]; then
        rm -rf "$TMP_UI_DIR"
    fi
    if [[ $status -eq 0 ]]; then
        return 0
    fi

    set +e
    case "$STAGE" in
        download)
            rm -rf "$NEW_DIR"
            warn "Update failed while fetching the new version. Nothing was changed."
            ;;
        swap)
            warn "Update failed before database migrations. Restoring the previous version..."
            if rollback_swap; then
                warn "Restored the previous version (${CURRENT_VERSION})."
            else
                warn "Automatic rollback failed. The previous version is in ${PREVIOUS_DIR}."
            fi
            info "Backup: $BACKUP_SUBDIR"
            ;;
        database)
            warn "Update failed during or after database migrations."
            warn "The panel is stopped to protect data integrity."
            info "Backup:           $BACKUP_SUBDIR"
            info "Previous version: $PREVIOUS_DIR"
            info "Fix the error and rerun this script, or restore the backup and move ${PREVIOUS_DIR} back."
            ;;
    esac

    exit "$status"
}

trap on_exit EXIT
trap 'abort_with_log "Update failed at line $LINENO."' ERR

banner "Panel Updater                                           "

check_root
echo ""
init_log "skyport-update"

# ── Check installation ───────────────────────────────────────

if [[ -x "$INSTALL_DIR/skyport-panel" ]]; then
    LEGACY=false
elif [[ -f "$INSTALL_DIR/artisan" ]]; then
    LEGACY=true
else
    error "No Skyport panel found at $INSTALL_DIR."
    exit 1
fi

if [[ ! -f "$INSTALL_DIR/.env" ]]; then
    error "No .env file found at $INSTALL_DIR/.env."
    exit 1
fi

PANEL_ARTIFACT=$(panel_release_artifact) || { error "Unsupported architecture: $(uname -m). Use x86_64 or aarch64."; exit 1; }
CURRENT_VERSION=$(installed_version "$INSTALL_DIR")
if $LEGACY; then
    success "Found the PHP Skyport panel at $INSTALL_DIR (${CURRENT_VERSION})"
else
    success "Found Skyport panel at $INSTALL_DIR (${CURRENT_VERSION})"
fi

# ── Determine update source ─────────────────────────────────

step "Update source"

if [[ "$CURRENT_VERSION" == *-edge* || ( $LEGACY == true && -d "$INSTALL_DIR/.git" ) ]]; then
    CHANNEL="edge"
    info "This installation follows bleeding edge: main will be built from source."
else
    CHANNEL="stable"
fi

if [[ "$CHANNEL" == "edge" && -n "$VERIFY_CHECKSUM" ]]; then
    error "--verify-checksum applies to release-based installations, not bleeding-edge builds."
    exit 1
fi

LATEST_TAG=""
if [[ "$CHANNEL" == "stable" ]]; then
    LATEST_TAG=$(latest_github_release "$PANEL_REPO")
    if [[ -z "$LATEST_TAG" ]]; then
        error "Could not find the latest Skyport Panel release on GitHub."
        exit 1
    fi
    info "Latest release: $LATEST_TAG"
    if [[ "$CURRENT_VERSION" == "${LATEST_TAG#v}" ]]; then
        success "Already on the latest release."
        if ! ask_yes_no "Reinstall ${LATEST_TAG} anyway?" "n"; then
            exit 0
        fi
    fi
fi

if $LEGACY; then
    echo ""
    warn "This upgrades the PHP panel to the Rust panel."
    info "Your database, .env, uploads and themes are kept. Everyone has to sign in again"
    info "afterwards. The Rust worker replaces the PHP worker and SSR is removed."
    warn "Drain pending PHP jobs before upgrading. The Rust worker expects Rust job payloads."
fi

echo ""
if ! ask_yes_no "Proceed with update?" "y"; then
    info "Update cancelled."
    exit 0
fi

# ── Back up database & .env ──────────────────────────────────

step "Preparing update"

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_SUBDIR="$INSTALL_DIR/storage/backups/${TIMESTAMP}"

backup_panel() {
    cd "$INSTALL_DIR"
    (umask 077 && mkdir -p "$BACKUP_SUBDIR")
    chmod 700 "$INSTALL_DIR/storage/backups" "$BACKUP_SUBDIR"

    chmod 600 .env
    cp -p .env "$BACKUP_SUBDIR/env"
    chmod 600 "$BACKUP_SUBDIR/env"

    local db_conn
    db_conn=$(read_env DB_CONNECTION)

    case "${db_conn:-sqlite}" in
        sqlite)
            local db_path
            db_path=$(read_env DB_DATABASE)
            [[ -n "$db_path" ]] || db_path="$INSTALL_DIR/database/database.sqlite"
            [[ "$db_path" == /* ]] || db_path="$INSTALL_DIR/$db_path"
            if [[ -f "$db_path" ]]; then
                check_command sqlite3 || DEBIAN_FRONTEND=noninteractive apt-get install -y sqlite3
                # VACUUM INTO writes a consistent snapshot, in WAL mode too.
                local quote="'" target="$BACKUP_SUBDIR/database.sqlite"
                local escaped="${target//$quote/$quote$quote}"
                (umask 077 && sqlite3 "$db_path" "VACUUM INTO '${escaped}'")
                echo "Backed up SQLite via VACUUM INTO to $BACKUP_SUBDIR/database.sqlite"
            fi
            ;;
        mysql | mariadb)
            local db_host db_port db_name db_user db_pass dump_bin
            db_host=$(read_env DB_HOST)
            db_port=$(read_env DB_PORT)
            db_name=$(read_env DB_DATABASE)
            db_user=$(read_env DB_USERNAME)
            db_pass=$(read_env DB_PASSWORD)
            dump_bin="mysqldump"
            check_command "$dump_bin" || dump_bin="mariadb-dump"
            (umask 077 && MYSQL_PWD="$db_pass" "$dump_bin" --single-transaction --no-tablespaces \
                -u"$db_user" -h"${db_host:-127.0.0.1}" -P"${db_port:-3306}" "$db_name" \
                > "$BACKUP_SUBDIR/database.sql")
            echo "Backed up MySQL/MariaDB to $BACKUP_SUBDIR/database.sql"
            ;;
        pgsql)
            local db_host db_port db_name db_user db_pass
            db_host=$(read_env DB_HOST)
            db_port=$(read_env DB_PORT)
            db_name=$(read_env DB_DATABASE)
            db_user=$(read_env DB_USERNAME)
            db_pass=$(read_env DB_PASSWORD)
            (umask 077 && PGPASSWORD="$db_pass" pg_dump \
                -U "$db_user" -h "${db_host:-127.0.0.1}" -p "${db_port:-5432}" \
                -f "$BACKUP_SUBDIR/database.sql" "$db_name")
            echo "Backed up PostgreSQL to $BACKUP_SUBDIR/database.sql"
            ;;
        *)
            echo "Warning: unsupported DB_CONNECTION '$db_conn': skipped the automatic database backup."
            ;;
    esac
}

run_step "Backing up database and .env" backup_panel || abort_with_log "Backup failed. Nothing was changed."

# ── Fetch the new version (the panel keeps running) ──────────

STAGE="download"

fetch_new_version() {
    rm -rf "$NEW_DIR"
    mkdir -p "$NEW_DIR"
    if [[ "$CHANNEL" == "stable" ]]; then
        fetch_panel_release "$LATEST_TAG" "$NEW_DIR" "$VERIFY_CHECKSUM"
    else
        build_panel_from_source "$NEW_DIR"
    fi
}

if [[ "$CHANNEL" == "stable" ]]; then
    run_step "Downloading ${LATEST_TAG} (${PANEL_ARTIFACT})" fetch_new_version
else
    run_step "Building the panel from source (this takes a while)" fetch_new_version
fi
NEW_VERSION=$(installed_version "$NEW_DIR")

# ── Swap in the new version ──────────────────────────────────

step "Installing ${NEW_VERSION}"

STAGE="swap"

swap_versions() {
    stop_panel_services
    rm -rf "$PREVIOUS_DIR"
    mv "$INSTALL_DIR" "$PREVIOUS_DIR"
    mv "$NEW_DIR" "$INSTALL_DIR"
    SWAPPED=true
    move_panel_data "$PREVIOUS_DIR" "$INSTALL_DIR"
    merge_release_storage "$INSTALL_DIR"
    if [[ -z "$(read_env TRUSTED_PROXIES)" ]]; then
        set_env_value "$INSTALL_DIR/.env" TRUSTED_PROXIES "127.0.0.1,::1"
    fi
    set_panel_permissions "$INSTALL_DIR" "$PANEL_USER" "$PANEL_GROUP"
}

# Not run_step: SWAPPED must be set in this shell for the rollback.
echo "=== [$(date '+%H:%M:%S')] Swapping in the new version ===" >> "$LOG_FILE"
swap_versions >> "$LOG_FILE" 2>&1
success "Swapped in the new version (previous kept in ${PREVIOUS_DIR})"

# ── Migrate & start ──────────────────────────────────────────

STAGE="database"

run_migrations() {
    panel_cmd "$INSTALL_DIR" "$PANEL_USER" migrate --force --no-interaction
}

run_step "Running migrations" run_migrations

start_services() {
    write_panel_services "$INSTALL_DIR" "$PANEL_USER" "$PANEL_GROUP"
    systemctl restart skyport-panel.service skyport-queue.service
    systemctl start skyport-scheduler.timer
    wait_for_panel && systemctl is-active --quiet skyport-queue.service
}

STAGE=""
if run_step "Starting the panel, queue worker and scheduler" start_services; then
    success "All services running"
else
    warn "Check service startup with: systemctl status skyport-panel skyport-queue"
fi

if [[ "$(read_env LOG_LEVEL)" == debug ]]; then
    warn "Existing LOG_LEVEL=debug logs SQL queries. Set LOG_LEVEL=warn in .env and restart skyport-panel and skyport-queue."
fi

ENV_APP_VERSION=$(read_env APP_VERSION)
if [[ -n "$ENV_APP_VERSION" && "$ENV_APP_VERSION" != "$NEW_VERSION" ]]; then
    warn ".env sets APP_VERSION=${ENV_APP_VERSION}, overriding the installed ${NEW_VERSION}. Remove it from .env, then run: systemctl restart skyport-panel"
fi

# ── Done ─────────────────────────────────────────────────────

trap - ERR

step "Update complete"

echo ""
echo -e "  ${ORANGE}╭──────────────────────────────────────────────────────╮${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${WHITE}Panel updated!${RESET}"
echo -e "  ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Previous:${RESET} ${DIM}${CURRENT_VERSION}${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Current:${RESET}  ${ORANGE_DARK}${NEW_VERSION}${RESET}"
echo -e "  ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Backup:${RESET}   ${DIM}${INSTALL_DIR}/storage/backups/${TIMESTAMP}${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Previous:${RESET} ${DIM}${PREVIOUS_DIR}${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Log:${RESET}      ${DIM}${LOG_FILE}${RESET}"
echo -e "  ${ORANGE}╰──────────────────────────────────────────────────────╯${RESET}"
echo ""
if $LEGACY; then
    info "Everyone needs to sign in again. Once you've checked the panel, the old PHP code"
    info "can be removed with: rm -rf ${PREVIOUS_DIR}"
fi
