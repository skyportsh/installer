#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
#  Skyport Panel Updater
# ──────────────────────────────────────────────────────────────

TMP_UI_DIR=""
STAGE=""
WAS_DOWN=false
PREVIOUS_COMMIT=""
BACKUP_SUBDIR=""
UPDATE_MODE=""
VERIFY_CHECKSUM="${SKYPORT_PANEL_SHA256:-}"
UI_CHECKSUM="${SKYPORT_UI_SHA256:-}"

INSTALL_DIR="/var/www/skyport"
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
    local key="$1"
    local line
    line=$(grep -m1 "^${key}=" "$INSTALL_DIR/.env" 2>/dev/null || true)
    line="${line#*=}"
    line="${line%$'\r'}"
    line="${line#\"}"
    line="${line%\"}"
    line="${line#\'}"
    line="${line%\'}"
    echo "$line"
}

composer_version() {
    sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$INSTALL_DIR/composer.json" | head -n 1 || true
}

go_online() {
    if [[ "$WAS_DOWN" == true ]]; then
        info "Panel was already in maintenance mode and stays there."
    else
        (cd "$INSTALL_DIR" && php artisan up 2>/dev/null || true)
    fi
}

rollback_code() {
    cd "$INSTALL_DIR"
    if [[ "$UPDATE_MODE" == "git" && -n "$PREVIOUS_COMMIT" ]]; then
        git reset --quiet --hard "$PREVIOUS_COMMIT" || return 1
        COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --no-interaction --optimize-autoloader --no-progress >> "$LOG_FILE" 2>&1 || return 1
        bun install --frozen-lockfile >> "$LOG_FILE" 2>&1 || bun install >> "$LOG_FILE" 2>&1 || true
    fi
    if [[ -n "$BACKUP_SUBDIR" && -d "$BACKUP_SUBDIR/build" ]]; then
        rm -rf "$INSTALL_DIR/public/build"
        cp -Rp "$BACKUP_SUBDIR/build" "$INSTALL_DIR/public/build"
    fi
    if [[ -n "$BACKUP_SUBDIR" && -d "$BACKUP_SUBDIR/ssr" ]]; then
        rm -rf "$INSTALL_DIR/bootstrap/ssr"
        cp -Rp "$BACKUP_SUBDIR/ssr" "$INSTALL_DIR/bootstrap/ssr"
    fi
    chown -R "$PANEL_USER:$PANEL_GROUP" "$INSTALL_DIR" 2>/dev/null || true
    chmod 600 "$INSTALL_DIR/.env" 2>/dev/null || true
    php artisan optimize:clear >> "$LOG_FILE" 2>&1 || true
    go_online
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
        code)
            warn "Update failed before database migrations."
            if [[ "$UPDATE_MODE" == "git" && -n "$PREVIOUS_COMMIT" ]]; then
                if rollback_code; then
                    warn "Rolled back to previous commit (${PREVIOUS_COMMIT:0:7}) and exited maintenance mode."
                else
                    warn "Automatic rollback failed. Panel stays in maintenance mode."
                    info "Previous commit: $PREVIOUS_COMMIT"
                    info "Backup: $BACKUP_SUBDIR"
                fi
            else
                warn "Release update failed before migrations. Panel stays in maintenance mode."
                info "Backup: $BACKUP_SUBDIR"
                info "Once resolved, run: cd $INSTALL_DIR && php artisan up"
            fi
            ;;
        database)
            warn "Update failed during or after database migrations."
            warn "Panel stays in maintenance mode to protect data integrity."
            info "Backup: $BACKUP_SUBDIR"
            [[ -n "$PREVIOUS_COMMIT" ]] && info "Previous commit: $PREVIOUS_COMMIT"
            info "Fix the error and retry, or restore the backup, then run: cd $INSTALL_DIR && php artisan up"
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

if [[ ! -f "$INSTALL_DIR/artisan" ]]; then
    error "No Skyport panel found at $INSTALL_DIR."
    exit 1
fi

if [[ ! -f "$INSTALL_DIR/.env" ]]; then
    error "No .env file found at $INSTALL_DIR/.env."
    exit 1
fi

CURRENT_VERSION=$(cd "$INSTALL_DIR" && php artisan tinker --no-interaction --execute "echo config('app.version');" 2>/dev/null || echo "unknown")
success "Found Skyport panel at $INSTALL_DIR (${CURRENT_VERSION})"

# ── Determine update source ─────────────────────────────────

step "Update source"

if [[ -d "$INSTALL_DIR/.git" ]]; then
    info "Installation is git-based (bleeding edge)."
    UPDATE_MODE="git"
    git config --global --add safe.directory "$INSTALL_DIR" 2>/dev/null || true
    if [[ -n "$(cd "$INSTALL_DIR" && git -c core.fileMode=false status --porcelain --untracked-files=no)" ]]; then
        warn "Local tracked files in $INSTALL_DIR have uncommitted modifications:"
        (cd "$INSTALL_DIR" && git -c core.fileMode=false status --short --untracked-files=no)
        error "Commit, stash, or revert local changes before updating."
        exit 1
    fi
else
    info "Installation is release-based (stable)."
    UPDATE_MODE="release"
fi

if [[ "$UPDATE_MODE" == "git" && -n "$VERIFY_CHECKSUM" ]]; then
    error "--verify-checksum applies to release-based installations, not git-based installs."
    exit 1
fi

LATEST_TAG=$(latest_github_release "skyportsh/panel")

if [[ "$UPDATE_MODE" == "release" && -n "$LATEST_TAG" ]]; then
    info "Latest release: $LATEST_TAG"
elif [[ "$UPDATE_MODE" == "git" ]]; then
    info "Will pull latest from main branch."
fi

if ! ask_yes_no "Proceed with update?" "y"; then
    info "Update cancelled."
    exit 0
fi

# ── Back up database, .env & assets ──────────────────────────

step "Preparing update"

if [[ -f "$INSTALL_DIR/storage/framework/down" ]]; then
    WAS_DOWN=true
fi

if [[ "$UPDATE_MODE" == "git" ]]; then
    PREVIOUS_COMMIT=$(cd "$INSTALL_DIR" && git rev-parse HEAD)
fi

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_SUBDIR="$INSTALL_DIR/storage/backups/${TIMESTAMP}"

backup_panel() {
    cd "$INSTALL_DIR"
    (umask 077 && mkdir -p "$BACKUP_SUBDIR")
    chmod 700 "$INSTALL_DIR/storage/backups" "$BACKUP_SUBDIR"

    chmod 600 .env
    cp -p .env "$BACKUP_SUBDIR/env"
    chmod 600 "$BACKUP_SUBDIR/env"
    [[ -n "$PREVIOUS_COMMIT" ]] && printf '%s\n' "$PREVIOUS_COMMIT" > "$BACKUP_SUBDIR/commit"
    [[ -d public/build ]] && cp -Rp public/build "$BACKUP_SUBDIR/build"
    [[ -d bootstrap/ssr ]] && cp -Rp bootstrap/ssr "$BACKUP_SUBDIR/ssr"

    local db_conn
    db_conn=$(read_env DB_CONNECTION)

    case "$db_conn" in
        sqlite)
            local db_path
            db_path=$(read_env DB_DATABASE)
            [[ -n "$db_path" ]] || db_path="$INSTALL_DIR/database/database.sqlite"
            if [[ -f "$db_path" ]]; then
                # VACUUM INTO produces a consistent snapshot even under WAL mode.
                (umask 077 && php -r '
                    $pdo = new PDO("sqlite:" . $argv[1]);
                    $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
                    $pdo->exec("VACUUM INTO " . $pdo->quote($argv[2]));
                ' "$db_path" "$BACKUP_SUBDIR/database.sqlite")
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
            echo "Warning: unsupported DB_CONNECTION '$db_conn' — skipped automatic DB dump."
            ;;
    esac
}

run_step "Backing up database, .env, and built assets" backup_panel

enter_maintenance() {
    cd "$INSTALL_DIR"
    [[ "$WAS_DOWN" == true ]] || php artisan down --retry=60 2>/dev/null || true
}

run_step "Entering maintenance mode" enter_maintenance
STAGE="code"

# ── Pull code ────────────────────────────────────────────────

step "Downloading update"

pull_code() {
    cd "$INSTALL_DIR"
    if [[ "$UPDATE_MODE" == "git" ]]; then
        git fetch --all --tags
        git reset --hard origin/main
    else
        if [[ -n "$LATEST_TAG" ]]; then
            (
                local tmp_dir tmp_tar tmp_src
                tmp_dir=$(secure_mktemp_dir)
                trap 'rm -rf -- "$tmp_dir"' EXIT
                tmp_tar="${tmp_dir}/panel-${LATEST_TAG}.tar.gz"
                tmp_src="${tmp_dir}/src"
                mkdir -p "$tmp_src"

                download_and_verify_github_tarball "skyportsh/panel" "$LATEST_TAG" "$tmp_tar" "$VERIFY_CHECKSUM" "Skyport Panel ${LATEST_TAG}"
                tar -xzf "$tmp_tar" --strip-components=1 -C "$tmp_src"

                # Preserve .env, database, storage, and vendor
                rsync -a --exclude='.env' --exclude='database/database.sqlite' \
                    --exclude='storage/logs' --exclude='storage/backups' \
                    --exclude='vendor' --exclude='node_modules' \
                    "$tmp_src/" "$INSTALL_DIR/"
            )
        else
            error "No release found and not a git installation."
            exit 1
        fi
    fi
}

run_step "Pulling latest code" pull_code

# ── Update dependencies ──────────────────────────────────────

step "Updating dependencies"

update_php_deps() {
    cd "$INSTALL_DIR"
    COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --no-interaction --optimize-autoloader --no-progress
}

update_js_deps() {
    cd "$INSTALL_DIR"
    bun install --frozen-lockfile 2>/dev/null || bun install
}

run_step "Installing PHP dependencies" update_php_deps
run_step "Installing JS dependencies" update_js_deps

# ── Build & migrate ──────────────────────────────────────────

step "Building"

generate_wayfinder() {
    cd "$INSTALL_DIR"
    php artisan wayfinder:generate --with-form --no-interaction
}

build_assets() {
    cd "$INSTALL_DIR"
    bun run build:ssr
}

run_migrations() {
    cd "$INSTALL_DIR"
    php artisan migrate --force --no-interaction
}

clear_caches() {
    cd "$INSTALL_DIR"
    php artisan optimize:clear
}

run_step "Generating route bindings" generate_wayfinder
run_step "Building assets" build_assets

STAGE="database"
run_step "Running migrations" run_migrations
run_step "Clearing caches" clear_caches

# ── Permissions ──────────────────────────────────────────────

fix_permissions() {
    cd "$INSTALL_DIR"
    chown -R "$PANEL_USER:$PANEL_GROUP" .
    if [[ -f .env ]]; then
        chown "$PANEL_USER:$PANEL_GROUP" .env
        chmod 600 .env
    fi
    find storage bootstrap/cache -path 'storage/backups' -prune -o -type d -exec chmod 755 {} +
    find storage bootstrap/cache -path 'storage/backups' -prune -o -type f -exec chmod 644 {} +
    if [[ -d storage/backups ]]; then
        find storage/backups -type d -exec chmod 700 {} +
        find storage/backups -type f \( -name 'env' -o -name '.env' -o -name '.env.*' -o -name 'database.*' \) -exec chmod 600 {} +
    fi
    if [[ -f database/database.sqlite ]]; then
        chown "$PANEL_USER:$PANEL_GROUP" database database/database.sqlite
        chmod 775 database
        chmod 664 database/database.sqlite
    fi
}

run_step "Fixing permissions" fix_permissions

# ── Restart services ─────────────────────────────────────────

step "Restarting services"

restart_services() {
    cd "$INSTALL_DIR"
    php artisan queue:restart 2>/dev/null || true
    if php artisan octane:status >/dev/null 2>&1; then
        php artisan octane:reload 2>/dev/null || true
    fi
    php artisan inertia:stop-ssr 2>/dev/null || true
    systemctl restart skyport-panel 2>/dev/null || true
    systemctl restart skyport-queue 2>/dev/null || true
    systemctl restart skyport-ssr 2>/dev/null || true
}

exit_maintenance() {
    go_online
}

run_step "Restarting services" restart_services
run_step "Exiting maintenance mode" exit_maintenance
STAGE=""

# Verify
sleep 2
FAILED=""
for svc in skyport-panel skyport-queue skyport-ssr; do
    if ! systemctl is-active --quiet "$svc"; then
        FAILED="$FAILED $svc"
    fi
done

if [[ -n "$FAILED" ]]; then
    warn "Some services may still be starting:$FAILED"
else
    success "All services running"
fi

NEW_VERSION=$(cd "$INSTALL_DIR" && php artisan tinker --no-interaction --execute "echo config('app.version');" 2>/dev/null || echo "unknown")
PANEL_PROTOCOL=$(cd "$INSTALL_DIR" && php artisan tinker --no-interaction --execute "echo config('app.protocol_version', '');" 2>/dev/null || true)
SHIPPED_VERSION=$(composer_version)
ENV_APP_VERSION=$(read_env APP_VERSION)

if [[ -n "$ENV_APP_VERSION" && -n "$SHIPPED_VERSION" && "$ENV_APP_VERSION" != "$SHIPPED_VERSION" ]]; then
    warn ".env sets APP_VERSION=${ENV_APP_VERSION} while composer.json reports ${SHIPPED_VERSION}. Remove APP_VERSION from .env to follow composer.json, then run: php artisan optimize:clear && systemctl restart skyport-panel"
fi
if [[ -n "$PANEL_PROTOCOL" ]]; then
    info "Panel protocol version: v${PANEL_PROTOCOL} (skyportd nodes only need a matching protocol version)."
fi

# ── Done ─────────────────────────────────────────────────────

trap - ERR

step "Update complete"

echo ""
echo -e "  ${ORANGE}╭──────────────────────────────────────────────────────╮${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${WHITE}Panel updated!${RESET}                                     ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Previous:${RESET} ${DIM}${CURRENT_VERSION}${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Current:${RESET}  ${ORANGE_DARK}${NEW_VERSION}${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Backup:${RESET} ${DIM}${BACKUP_SUBDIR}${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Log:${RESET}    ${DIM}${LOG_FILE}${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}╰──────────────────────────────────────────────────────╯${RESET}"
echo ""
