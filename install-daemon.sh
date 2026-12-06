#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────
#  skyportd Daemon Installer
# ──────────────────────────────────────────────────────────────

TMP_UI_DIR=""
VERIFY_CHECKSUM="${SKYPORTD_SHA256:-}"
UI_CHECKSUM="${SKYPORT_UI_SHA256:-}"

cleanup_tmp() {
    if [[ -n "$TMP_UI_DIR" && -d "$TMP_UI_DIR" ]]; then
        rm -rf "$TMP_UI_DIR"
    fi
}
trap cleanup_tmp EXIT

usage() {
    cat <<'EOF'
Usage: install-daemon.sh [OPTIONS]

Options:
  --verify-checksum <sha256>     Expected SHA-256 digest for the skyportd release binary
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

INSTALL_DIR="/etc/skyportd"
DAEMON_USER="root"

trap 'abort_with_log "Installation failed unexpectedly at line $LINENO."' ERR

# ── Preflight ────────────────────────────────────────────────

banner "Daemon Installer                                        "

check_root
check_os
check_disk_space 500 "$INSTALL_DIR"

echo ""
init_log "skyport-install"

# ── Architecture ─────────────────────────────────────────────

ARCH=$(uname -m)
case "$ARCH" in
    x86_64)  ARTIFACT="skyportd-linux-x86_64" ;;
    aarch64) ARTIFACT="skyportd-linux-aarch64" ;;
    riscv64) ARTIFACT="skyportd-linux-riscv64" ;;
    *)
        error "Unsupported architecture: $ARCH"
        info "Supported: x86_64, aarch64, riscv64"
        exit 1 ;;
esac
success "Architecture: $ARCH"

# ── Existing installation ────────────────────────────────────

if [[ -f "$INSTALL_DIR/skyportd" ]]; then
    warn "An existing skyportd installation was found at $INSTALL_DIR."
    info "Reinstalling replaces the binary and enrols this node again."
    info "Server files, backups and the server list in $INSTALL_DIR are kept."
    info "If you enrol with a new panel, skyportd moves an old server's files to"
    info "$INSTALL_DIR/volumes/.skyport-retired/ when a new server takes its id."
    info "To update without enrolling again, run update-daemon.sh instead."
    echo ""
    if ask_yes_no "Reinstall skyportd?" "n"; then
        systemctl stop skyportd 2>/dev/null || true
        rm -f "$INSTALL_DIR/skyportd"
        success "Removed existing binary."
    else
        error "Installation cancelled."
        exit 1
    fi
fi

# ── Release channel ──────────────────────────────────────────

step "Release channel"

CHANNEL_CHOICE=$(ask_choice "Which release channel?" "Stable (latest release — recommended)" "Bleeding edge (main branch)")
if [[ "$CHANNEL_CHOICE" == "2" ]]; then
    CHANNEL="edge"
    warn "Bleeding edge uses the latest commit on main."
    warn "Building from source requires Rust and may take several minutes."
    echo ""
    if ! ask_yes_no "Continue with bleeding edge?" "n"; then
        CHANNEL="stable"
    fi
else
    CHANNEL="stable"
fi
if [[ "$CHANNEL" == "edge" && -n "$VERIFY_CHECKSUM" ]]; then
    error "--verify-checksum applies to stable release binaries, not bleeding-edge source builds."
    exit 1
fi
success "Channel: $CHANNEL"

# ── Docker ───────────────────────────────────────────────────

step "Docker"

if check_command docker; then
    local_docker_version=$(docker --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+' || echo "unknown")
    success "Docker found: $local_docker_version"
else
    info "Docker is required for running game servers."
    echo ""
    if ask_yes_no "Install Docker?" "y"; then
        install_docker() {
            # Configure Docker's official signed APT repository rather than piping get.docker.com to sh.
            # shellcheck source=/dev/null
            source /etc/os-release
            apt-get update -qq
            DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gnupg lsb-release

            install_verified_gpg_keyring "https://download.docker.com/linux/${ID}/gpg" "/etc/apt/keyrings/docker.gpg" "Docker APT"

            local arch codename
            arch=$(dpkg --print-architecture)
            codename="${VERSION_CODENAME:-$(lsb_release -cs)}"
            if ! curl_https --head "https://download.docker.com/linux/${ID}/dists/${codename}/Release" >/dev/null 2>&1; then
                if [[ "$ID" == "debian" ]]; then
                    codename="bookworm"
                fi
            fi

            echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/${ID} ${codename} stable" \
                > /etc/apt/sources.list.d/docker.list

            apt-get update -y
            DEBIAN_FRONTEND=noninteractive apt-get install -y \
                docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
            systemctl enable --now docker
        }
        run_step "Installing Docker" install_docker
    else
        warn "Skipping Docker. skyportd will not be able to manage servers."
    fi
fi

# ── Confirm ──────────────────────────────────────────────────

step "Installation summary"

info "Channel:    ${CHANNEL}"
info "Binary:     ${ARTIFACT}"
info "Install to: ${INSTALL_DIR}"
echo ""

if ! ask_yes_no "Begin installation?" "y"; then
    info "Installation cancelled."
    exit 0
fi

# ── Install ──────────────────────────────────────────────────

step "Installing skyportd"

install_daemon_stable() {
    local tag
    tag=$(latest_github_release "skyportsh/skyportd")
    if [[ -z "$tag" ]]; then
        if [[ -n "$VERIFY_CHECKSUM" ]]; then
            echo "ABORT: No stable release found for skyportsh/skyportd while --verify-checksum was requested." >&2
            return 1
        fi
        echo "No stable release found, falling back to main branch." >> "$LOG_FILE"
        install_daemon_edge
        return
    fi

    (
        local tmp_dir tmp_bin
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        tmp_bin="${tmp_dir}/${ARTIFACT}"

        download_and_verify_github_asset "skyportsh/skyportd" "$tag" "$ARTIFACT" "$tmp_bin" "$VERIFY_CHECKSUM" "skyportd ${tag} (${ARTIFACT})"
        mkdir -p "$INSTALL_DIR"
        install -m 0755 "$tmp_bin" "$INSTALL_DIR/skyportd"
    )
}

install_daemon_edge() {
    # Ensure build tools are available
    DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential pkg-config git >> "$LOG_FILE" 2>&1

    if ! check_command cargo; then
        install_rustup
        # shellcheck source=/dev/null
        source "$HOME/.cargo/env"
    fi

    (
        local build_dir
        build_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$build_dir"' EXIT
        git clone --depth 1 https://github.com/skyportsh/skyportd.git "$build_dir"
        cd "$build_dir"
        cargo build --release
        mkdir -p "$INSTALL_DIR"
        install -m 0755 target/release/skyportd "$INSTALL_DIR/skyportd"
    )
}

# skyportd shells out to zip/unzip for file manager archive and extract.
install_runtime_deps() {
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y zip unzip
}

run_step "Installing runtime dependencies (zip, unzip)" install_runtime_deps

if [[ "$CHANNEL" == "stable" ]]; then
    run_step "Downloading skyportd" install_daemon_stable
else
    run_step "Building skyportd from source (this takes a while)" install_daemon_edge
fi

if [[ ! -x "$INSTALL_DIR/skyportd" ]]; then
    abort_with_log "skyportd binary not found after installation."
fi

# ── Config ───────────────────────────────────────────────────

setup_config() {
    mkdir -p "$INSTALL_DIR/config" "$INSTALL_DIR/volumes"
    if [[ ! -f "$INSTALL_DIR/config/default.toml" ]]; then
        cat > "$INSTALL_DIR/config/default.toml" <<'TOML'
[daemon]
name = "skyportd"
uuid = "00000000-0000-0000-0000-000000000000"
tick_interval = "5s"
shutdown_timeout = "30s"

[panel]
url = "http://127.0.0.1:8000"
configuration_token = ""

[logging]
level = "info"
format = "pretty"

[runtime]
worker_threads = 0
TOML
    fi
}

run_step "Setting up configuration" setup_config

# ── Systemd ──────────────────────────────────────────────────

step "Creating systemd service"

create_service() {
    cat > /etc/systemd/system/skyportd.service <<SERVICE
[Unit]
Description=skyportd — Skyport Daemon
After=docker.service network.target
Wants=docker.service
StartLimitBurst=5
StartLimitIntervalSec=60

[Service]
User=${DAEMON_USER}
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/skyportd
Restart=always
RestartSec=5
# Each running server holds a docker logs process and its pipes, and every
# docker command is a process: hundreds of servers need far more than the
# 1024 open files and default task limit a plain unit gets.
LimitNOFILE=1048576
TasksMax=infinity
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SERVICE

    systemctl daemon-reload
    systemctl enable skyportd
}

run_step "Creating skyportd service" create_service

# ── Configuration ────────────────────────────────────────────

step "Daemon configuration"

info "skyportd needs a panel URL and configuration token to enroll."
echo ""

if ask_yes_no "Configure skyportd now?" "y"; then
    PANEL_URL=$(ask "Panel URL" "https://panel.example.com")
    CONFIG_TOKEN=$(ask "Configuration token (from panel)")

    if [[ -n "$PANEL_URL" && -n "$CONFIG_TOKEN" ]]; then
        (umask 077 && cat > "$INSTALL_DIR/config/local.toml" <<TOML
[panel]
url = "${PANEL_URL}"
configuration_token = "${CONFIG_TOKEN}"
TOML
)
        chmod 0600 "$INSTALL_DIR/config/local.toml"
        success "Configuration saved."
        info "Starting skyportd..."
        systemctl start skyportd
        sleep 4

        if systemctl is-active --quiet skyportd; then
            success "skyportd is running and enrolled!"
        else
            warn "skyportd may still be enrolling. Check logs:"
            info "journalctl -u skyportd -f"
        fi
    else
        warn "Missing values. Configure later with: cd $INSTALL_DIR && ./skyportd --configure"
    fi
else
    info "Configure later: cd ${INSTALL_DIR} && ./skyportd --configure"
fi

# ── Done ─────────────────────────────────────────────────────

trap - ERR

step "Installation complete"

echo ""
echo -e "  ${ORANGE}╭──────────────────────────────────────────────────────╮${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${WHITE}skyportd is installed!${RESET}                             ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Binary:${RESET}  ${ORANGE_DARK}${INSTALL_DIR}/skyportd${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Config:${RESET}  ${ORANGE_DARK}${INSTALL_DIR}/config/${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Volumes:${RESET} ${ORANGE_DARK}${INSTALL_DIR}/volumes/${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}   ${GRAY}Commands:${RESET}                                           ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}systemctl status skyportd${RESET}                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}journalctl -u skyportd -f${RESET}                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}│${RESET}     ${DIM}cd ${INSTALL_DIR} && ./skyportd --configure${RESET}"
echo -e "  ${ORANGE}│${RESET}                                                      ${ORANGE}│${RESET}"
echo -e "  ${ORANGE}╰──────────────────────────────────────────────────────╯${RESET}"
echo ""
