#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
#  skyportd Daemon Updater
# ──────────────────────────────────────────────────────────────

TMP_UI_DIR=""
TMP_WORK_DIR=""
VERIFY_CHECKSUM="${SKYPORTD_SHA256:-}"
UI_CHECKSUM="${SKYPORT_UI_SHA256:-}"
REQUESTED_VERSION=""

cleanup_tmp() {
    if [[ -n "$TMP_UI_DIR" && -d "$TMP_UI_DIR" ]]; then
        rm -rf "$TMP_UI_DIR"
    fi
    if [[ -n "$TMP_WORK_DIR" && -d "$TMP_WORK_DIR" ]]; then
        rm -rf "$TMP_WORK_DIR"
    fi
}
trap cleanup_tmp EXIT

usage() {
    cat <<'EOF'
Usage: update-daemon.sh [OPTIONS] [VERSION|main|edge]

Options:
  --verify-checksum <sha256>     Expected SHA-256 digest for the skyportd release binary
  --verify-ui-checksum <sha256>  Expected SHA-256 digest when remotely fetching lib/ui.sh
  --edge                         Build latest main branch from source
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
        --edge)
            REQUESTED_VERSION="--edge"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "Error: Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            if [[ -z "$REQUESTED_VERSION" ]]; then
                REQUESTED_VERSION="$1"
                shift
            else
                echo "Error: Unexpected positional argument: $1" >&2
                usage >&2
                exit 1
            fi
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

INSTALL_DIR="/etc/skyportd"

trap 'abort_with_log "Update failed at line $LINENO."' ERR

banner "Daemon Updater                                          "

check_root
echo ""
init_log "skyport-update"

# ── Helpers ──────────────────────────────────────────────────

normalize_version() {
    local v="$1"
    [[ "$v" =~ ^v?[A-Za-z0-9._-]+$ ]] || return 1
    [[ "$v" == v* ]] || v="v$v"
    echo "$v"
}

is_edge_selector() {
    case "$1" in
        main | edge | --edge) return 0 ;;
        *) return 1 ;;
    esac
}

read_binary_version() {
    local version
    if version=$("$INSTALL_DIR/skyportd" --help 2>/dev/null | awk 'NR==1 && $1 == "skyportd" {print $2}'); then
        if [[ -n "$version" ]]; then
            echo "$version"
            return 0
        fi
    fi
    echo "unknown"
}

service_is_stable() {
    local i
    for i in 1 2 3 4; do
        sleep 1
        systemctl is-active --quiet skyportd || return 1
    done
    return 0
}

# ── Check installation ───────────────────────────────────────

if [[ ! -x "$INSTALL_DIR/skyportd" ]]; then
    error "No skyportd binary found at $INSTALL_DIR/skyportd."
    exit 1
fi

CURRENT_VERSION=$(read_binary_version)
success "Found skyportd ${CURRENT_VERSION}"

# ── Architecture ─────────────────────────────────────────────

ARCH=$(uname -m)
case "$ARCH" in
    x86_64)  ARTIFACT="skyportd-linux-x86_64" ;;
    aarch64) ARTIFACT="skyportd-linux-aarch64" ;;
    riscv64) ARTIFACT="skyportd-linux-riscv64" ;;
    *) error "Unsupported architecture: $ARCH"; exit 1 ;;
esac

# ── Determine update source ─────────────────────────────────

step "Update source"

LATEST_TAG=$(latest_github_release "skyportsh/skyportd")
TARGET_TAG=""

if [[ -n "$REQUESTED_VERSION" ]]; then
    if is_edge_selector "$REQUESTED_VERSION"; then
        info "Target: main branch (bleeding edge — build from source)"
        UPDATE_MODE="source"
    else
        if ! TARGET_TAG=$(normalize_version "$REQUESTED_VERSION"); then
            error "Invalid version format: $REQUESTED_VERSION"
            exit 1
        fi
        info "Target version: $TARGET_TAG"
        UPDATE_MODE="release"
    fi
elif [[ -n "$LATEST_TAG" ]]; then
    info "Latest release: $LATEST_TAG"
    info "Compatibility is checked via protocol_version (app versions between panel and skyportd can differ)."
    CHOSEN=$(ask "Version to install (or 'main' for bleeding edge)" "$LATEST_TAG")
    if is_edge_selector "$CHOSEN"; then
        info "Target: main branch (bleeding edge — build from source)"
        UPDATE_MODE="source"
    else
        if ! TARGET_TAG=$(normalize_version "$CHOSEN"); then
            error "Invalid version format: $CHOSEN"
            exit 1
        fi
        UPDATE_MODE="release"
    fi
else
    info "No stable release found — will build from source."
    UPDATE_MODE="source"
fi

if [[ "$UPDATE_MODE" == "source" && -n "$VERIFY_CHECKSUM" ]]; then
    error "--verify-checksum applies to stable release binaries, not bleeding-edge source builds."
    exit 1
fi

info "Ensure your panel supports this skyportd release's protocol_version (${TARGET_TAG:-main})."
if ! ask_yes_no "Proceed with update?" "y"; then
    info "Update cancelled."
    exit 0
fi

# ── Download / build to temp before stopping service ─────────

step "Downloading update"

TMP_WORK_DIR=$(secure_mktemp_dir)
STAGED_BIN="$TMP_WORK_DIR/skyportd"

download_release() {
    download_and_verify_github_asset "skyportsh/skyportd" "$TARGET_TAG" "$ARTIFACT" "$STAGED_BIN" "$VERIFY_CHECKSUM" "skyportd ${TARGET_TAG} (${ARTIFACT})"
    chmod +x "$STAGED_BIN"
}

build_from_source() {
    apt-get update -qq >> "$LOG_FILE" 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential pkg-config git >> "$LOG_FILE" 2>&1
    [[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
    if ! check_command cargo; then
        install_rustup
        # shellcheck source=/dev/null
        source "$HOME/.cargo/env"
    fi
    local build_dir="$TMP_WORK_DIR/src"
    git clone --depth 1 https://github.com/skyportsh/skyportd.git "$build_dir"
    cd "$build_dir"
    cargo build --release
    cp target/release/skyportd "$STAGED_BIN"
    chmod +x "$STAGED_BIN"
    cd /
}

# skyportd shells out to zip/unzip for file manager archive and extract;
# older installs never received them, so ensure they exist on every update.
install_runtime_deps() {
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y zip unzip
}

run_step "Installing runtime dependencies (zip, unzip)" install_runtime_deps

if [[ "$UPDATE_MODE" == "release" ]]; then
    run_step "Downloading ${TARGET_TAG}" download_release
else
    run_step "Building from source (this takes a while)" build_from_source
fi

if [[ ! -x "$STAGED_BIN" ]]; then
    abort_with_log "Staged skyportd binary not found after download/build."
fi

# ── Stop service & consistent backup ─────────────────────────

step "Preparing update"

WAS_ACTIVE=false
if systemctl is-active --quiet skyportd; then
    WAS_ACTIVE=true
fi

stop_daemon() {
    systemctl stop skyportd 2>/dev/null || true
}

run_step "Stopping skyportd" stop_daemon

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_SUBDIR="$INSTALL_DIR/backups/${TIMESTAMP}"

backup_daemon() {
    (umask 077 && mkdir -p "$BACKUP_SUBDIR")
    chmod 700 "$BACKUP_SUBDIR"
    cp -p "$INSTALL_DIR/skyportd" "$BACKUP_SUBDIR/skyportd"
    if [[ -d "$INSTALL_DIR/config" ]]; then
        cp -rp "$INSTALL_DIR/config" "$BACKUP_SUBDIR/config"
    fi
    # SQLite registry is copied while skyportd is stopped so WAL/SHM stay consistent.
    local db_file
    for db_file in "$INSTALL_DIR"/skyportd.db*; do
        if [[ -f "$db_file" ]]; then
            cp -p "$db_file" "$BACKUP_SUBDIR/"
        fi
    done
    echo "Backed up to $BACKUP_SUBDIR"
}

run_step "Backing up binary, config, and database" backup_daemon

# ── Install new binary ───────────────────────────────────────

install_staged_binary() {
    install -m 0755 "$STAGED_BIN" "$INSTALL_DIR/skyportd"
}

run_step "Installing new binary" install_staged_binary

# Installers before December 2026 put the start limits in [Service], where systemd ignores them.
fix_service_start_limits() {
    local unit=/etc/systemd/system/skyportd.service
    [[ -f "$unit" ]] || return 0
    if awk '/^\[/ { in_service = ($0 == "[Service]") } in_service && /^StartLimit(Burst|IntervalSec)=/ { found = 1 } END { exit !found }' "$unit"; then
        sed -i '/^StartLimitBurst=/d; /^StartLimitIntervalSec=/d' "$unit"
        sed -i 's/^\[Unit\]$/[Unit]\nStartLimitBurst=5\nStartLimitIntervalSec=60/' "$unit"
        systemctl daemon-reload
    fi
}

# Installers before December 2026 left the open-file and task limits at their defaults, which
# run out at a few hundred servers. Limits an administrator set themselves are kept.
fix_service_resource_limits() {
    local unit=/etc/systemd/system/skyportd.service changed=0
    [[ -f "$unit" ]] || return 0
    if ! grep -q '^LimitNOFILE=' "$unit"; then
        sed -i 's/^\[Service\]$/[Service]\nLimitNOFILE=1048576/' "$unit"
        changed=1
    fi
    if ! grep -q '^TasksMax=' "$unit"; then
        sed -i 's/^\[Service\]$/[Service]\nTasksMax=infinity/' "$unit"
        changed=1
    fi
    if [[ $changed -eq 1 ]]; then
        systemctl daemon-reload
    fi
}

run_step "Checking the skyportd service" fix_service_start_limits
run_step "Checking the skyportd service limits" fix_service_resource_limits

# ── Start & verify with rollback ─────────────────────────────

rollback_daemon() {
    warn "Rolling back skyportd to previous version..."
    systemctl stop skyportd 2>/dev/null || true
    install -m 0755 "$BACKUP_SUBDIR/skyportd" "$INSTALL_DIR/skyportd"
    if [[ -f "$BACKUP_SUBDIR/skyportd.db" ]]; then
        rm -f -- "$INSTALL_DIR/skyportd.db" "$INSTALL_DIR/skyportd.db-wal" "$INSTALL_DIR/skyportd.db-shm"
        local db_file
        for db_file in "$BACKUP_SUBDIR"/skyportd.db*; do
            if [[ -f "$db_file" ]]; then
                cp -p "$db_file" "$INSTALL_DIR/"
            fi
        done
    fi
    systemctl reset-failed skyportd 2>/dev/null || true
    systemctl start skyportd || true
    if service_is_stable; then
        warn "Rolled back to ${CURRENT_VERSION}. skyportd is running again."
    else
        error "Rollback completed, but skyportd still failed to start. Check: journalctl -u skyportd -n 50"
    fi
    exit 1
}

step "Restarting"

if [[ "$WAS_ACTIVE" == false ]]; then
    info "skyportd was stopped before the update and remains stopped."
else
    trap - ERR
    systemctl reset-failed skyportd 2>/dev/null || true
    systemctl start skyportd || true

    if service_is_stable; then
        success "skyportd is running"
    else
        error "New skyportd binary failed to stay active."
        journalctl -u skyportd -n 20 --no-pager >&2 || true
        if ask_yes_no "Roll back to ${CURRENT_VERSION}?" "y"; then
            rollback_daemon
        else
            warn "Update kept, but skyportd is not running. Backup: ${BACKUP_SUBDIR}"
            exit 1
        fi
    fi
fi

NEW_VERSION=$(read_binary_version)

# ── Done ─────────────────────────────────────────────────────

trap - ERR

step "Update complete"

echo ""
echo -e "  ${ORANGE}╭──────────────────────────────────────────────────────╮${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${WHITE}skyportd updated!${RESET}                                 ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Previous:${RESET} ${DIM}${CURRENT_VERSION}${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Current:${RESET}  ${ORANGE_DARK}${NEW_VERSION}${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Backup:${RESET} ${DIM}${BACKUP_SUBDIR}${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Log:${RESET}    ${DIM}${LOG_FILE}${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}╰──────────────────────────────────────────────────────╯${RESET}"
echo ""
