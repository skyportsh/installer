#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
#  skyportd Daemon Updater
# ──────────────────────────────────────────────────────────────

TMP_UI_DIR=""
TMP_WORK_DIR=""

cleanup_tmp() {
    [[ -n "$TMP_UI_DIR" && -d "$TMP_UI_DIR" ]] && rm -rf "$TMP_UI_DIR"
    [[ -n "$TMP_WORK_DIR" && -d "$TMP_WORK_DIR" ]] && rm -rf "$TMP_WORK_DIR"
}
trap cleanup_tmp EXIT

INSTALLER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "$INSTALLER_DIR/lib/ui.sh" ]]; then
    TMP_UI_DIR=$(mktemp -d)
    INSTALLER_DIR="$TMP_UI_DIR"
    mkdir -p "$INSTALLER_DIR/lib"
    apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq curl >/dev/null 2>&1
    curl -fsSL "https://raw.githubusercontent.com/skyportsh/installer/main/lib/ui.sh" -o "$INSTALLER_DIR/lib/ui.sh"
fi
# shellcheck source=lib/ui.sh
source "$INSTALLER_DIR/lib/ui.sh"

INSTALL_DIR="/etc/skyportd"
LOG_FILE="/tmp/skyport-update.log"
REQUESTED_VERSION="${1:-}"

trap 'abort_with_log "Update failed at line $LINENO."' ERR

banner "Daemon Updater                                          "

check_root
echo ""
install -m 600 /dev/null "$LOG_FILE"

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

info "Ensure your panel supports this skyportd release's protocol_version (${TARGET_TAG:-main})."
if ! ask_yes_no "Proceed with update?" "y"; then
    info "Update cancelled."
    exit 0
fi

# ── Download / build to temp before stopping service ─────────

step "Downloading update"

TMP_WORK_DIR=$(mktemp -d)
STAGED_BIN="$TMP_WORK_DIR/skyportd"

download_release() {
    curl -fsSL --retry 3 "https://github.com/skyportsh/skyportd/releases/download/${TARGET_TAG}/${ARTIFACT}" \
        -o "$STAGED_BIN"
    chmod +x "$STAGED_BIN"
}

build_from_source() {
    apt-get update -qq >> "$LOG_FILE" 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential pkg-config git >> "$LOG_FILE" 2>&1
    [[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
    if ! check_command cargo; then
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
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
