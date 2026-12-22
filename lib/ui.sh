#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
#  Skyport Installer — shared UI helpers
# ──────────────────────────────────────────────────────────────

ORANGE='\033[38;2;240;90;36m'
ORANGE_DARK='\033[38;2;217;36;0m'
GRAY='\033[38;2;120;120;120m'
GRAY_DARK='\033[38;2;55;55;55m'
WHITE='\033[1;37m'
DIM='\033[2m'
BOLD='\033[1m'
RESET='\033[0m'
RED='\033[38;2;220;50;50m'
GREEN='\033[38;2;80;200;120m'

LOG_FILE="${LOG_FILE:-}"

init_log() {
    local prefix="${1:-skyport-install}"
    LOG_FILE=$(mktemp "/tmp/${prefix}.XXXXXXXXXX.log")
    chmod 600 "$LOG_FILE"
}

_ensure_log_file() {
    if [[ -z "${LOG_FILE:-}" ]]; then
        init_log
    elif [[ -L "$LOG_FILE" || -d "$LOG_FILE" ]]; then
        error "Refusing unsafe log path: $LOG_FILE"
        exit 1
    fi
}

banner() {
    clear 2>/dev/null || true
    echo ""
    echo -e "  ${ORANGE}Skyport${RESET} ${GRAY}— ${DIM}$1${RESET}"
    echo ""
}

info()    { echo -e "  ${GRAY}›${RESET} $1"; }
success() { echo -e "  ${ORANGE}✓${RESET} $1"; }
warn()    { echo -e "  ${ORANGE_DARK}!${RESET} ${ORANGE_DARK}$1${RESET}"; }
error()   { echo -e "  ${RED}✗${RESET} ${RED}$1${RESET}"; }
step()    { echo ""; echo -e "  ${ORANGE}─── ${WHITE}$1${RESET}"; echo ""; }

ask() {
    local prompt="$1" default="${2:-}" __result
    if [[ -n "$default" ]]; then
        echo -ne "  ${ORANGE}›${RESET} ${GRAY}${prompt}${RESET} ${GRAY_DARK}[${ORANGE_DARK}${default}${GRAY_DARK}]${RESET}: " >&2
    else
        echo -ne "  ${ORANGE}›${RESET} ${GRAY}${prompt}${RESET}: " >&2
    fi
    read -r __result
    echo "${__result:-$default}"
}

ask_password() {
    local prompt="$1" __result
    echo -ne "  ${ORANGE}›${RESET} ${GRAY}${prompt}${RESET}: " >&2
    read -rs __result
    echo "" >&2
    echo "$__result"
}

ask_yes_no() {
    local prompt="$1" default="${2:-y}" __result
    if [[ "$default" == "y" ]]; then
        echo -ne "  ${ORANGE}›${RESET} ${GRAY}${prompt}${RESET} ${GRAY_DARK}[${ORANGE_DARK}Y/n${GRAY_DARK}]${RESET}: " >&2
    else
        echo -ne "  ${ORANGE}›${RESET} ${GRAY}${prompt}${RESET} ${GRAY_DARK}[${ORANGE_DARK}y/N${GRAY_DARK}]${RESET}: " >&2
    fi
    read -r __result
    [[ "${__result:-$default}" =~ ^[Yy] ]]
}

ask_choice() {
    local prompt="$1"; shift; local options=("$@") i=1 __choice
    echo -e "  ${ORANGE}›${RESET} ${GRAY}${prompt}${RESET}" >&2
    for opt in "${options[@]}"; do
        echo -e "    ${ORANGE_DARK}${i})${RESET} ${GRAY}${opt}${RESET}" >&2
        ((i++))
    done
    echo -ne "  ${ORANGE}›${RESET} ${GRAY}Choice${RESET}: " >&2
    read -r __choice
    if [[ "$__choice" -ge 1 && "$__choice" -le "${#options[@]}" ]] 2>/dev/null; then
        echo "$__choice"
    else
        echo "1"
    fi
}

spinner() {
    local pid=$1 label="$2"
    local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') i=0
    while kill -0 "$pid" 2>/dev/null; do
        printf "\r  ${ORANGE}%s${RESET} ${GRAY}%s${RESET}  " "${frames[$i]}" "$label" >&2
        i=$(( (i + 1) % ${#frames[@]} ))
        sleep 0.1
    done
    wait "$pid"; local exit_code=$?
    printf "\r" >&2
    if [[ $exit_code -eq 0 ]]; then
        success "$label"
    else
        error "$label — check ${LOG_FILE:-log} for details"
    fi
    return $exit_code
}

run_step() {
    local label="$1"; shift
    _ensure_log_file
    echo "=== [$(date '+%H:%M:%S')] $label ===" >> "$LOG_FILE"
    "$@" >> "$LOG_FILE" 2>&1 &
    spinner $! "$label"
}

# Retry a command up to N times with delay
retry() {
    local attempts="$1" delay="$2" label="$3"; shift 3
    _ensure_log_file
    local i
    for ((i=1; i<=attempts; i++)); do
        if "$@" >> "$LOG_FILE" 2>&1; then
            return 0
        fi
        if [[ $i -lt $attempts ]]; then
            echo "  Attempt $i/$attempts failed for: $label — retrying in ${delay}s..." >> "$LOG_FILE"
            sleep "$delay"
        fi
    done
    return 1
}

run_step_retry() {
    local label="$1" attempts="$2" delay="$3"; shift 3
    _ensure_log_file
    echo "=== [$(date '+%H:%M:%S')] $label (up to $attempts attempts) ===" >> "$LOG_FILE"
    retry "$attempts" "$delay" "$label" "$@" &
    spinner $! "$label"
}

abort_with_log() {
    echo ""
    error "$1"
    if [[ -n "${LOG_FILE:-}" && -f "$LOG_FILE" && ! -L "$LOG_FILE" ]]; then
        error "See $LOG_FILE for full details."
        echo ""
        echo -e "  ${DIM}Last 15 lines of log:${RESET}"
        tail -15 "$LOG_FILE" 2>/dev/null | while IFS= read -r line; do
            echo -e "  ${GRAY_DARK}│${RESET} ${DIM}$line${RESET}"
        done
    fi
    echo ""
    exit 1
}

check_os() {
    if [[ ! -f /etc/os-release ]]; then
        error "Cannot detect operating system."
        exit 1
    fi
    # shellcheck source=/dev/null
    source /etc/os-release
    case "$ID" in
        ubuntu)
            case "$VERSION_ID" in
                24.04) ;;
                *) error "Ubuntu $VERSION_ID is not supported. Use Ubuntu 24.04."; exit 1 ;;
            esac ;;
        debian)
            case "$VERSION_ID" in
                13) ;;
                *) error "Debian $VERSION_ID is not supported. Use Debian 13."; exit 1 ;;
            esac ;;
        *) error "$PRETTY_NAME is not supported. Use Ubuntu 24.04 or Debian 13."; exit 1 ;;
    esac
    success "Detected $PRETTY_NAME"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        error "This installer must be run as root."
        exit 1
    fi
}

check_disk_space() {
    local required_mb="$1" check_path="$2"
    # Walk up to find an existing directory
    while [[ ! -d "$check_path" && "$check_path" != "/" ]]; do
        check_path="$(dirname "$check_path")"
    done
    local available_mb
    available_mb=$(df -m "$check_path" 2>/dev/null | awk 'NR==2{print $4}')
    if [[ -z "$available_mb" ]]; then
        warn "Could not check disk space."
        return 0
    fi
    if [[ "$available_mb" -lt "$required_mb" ]]; then
        error "Not enough disk space. Need ${required_mb}MB, have ${available_mb}MB."
        exit 1
    fi
    success "Disk space: ${available_mb}MB available"
}

check_memory() {
    local available_mb
    available_mb=$(free -m 2>/dev/null | awk '/Mem:/{print $7}') || true
    if [[ -n "$available_mb" ]] && [[ "$available_mb" -lt 256 ]]; then
        warn "Low memory: ${available_mb}MB available. Installation may be slow."
    fi
}

check_port_available() {
    local port="$1"
    if check_command ss; then
        if ss -tlnp 2>/dev/null | grep -q ":${port} "; then
            return 1
        fi
    elif check_command netstat; then
        if netstat -tlnp 2>/dev/null | grep -q ":${port} "; then
            return 1
        fi
    fi
    return 0
}

check_command() {
    command -v "$1" &>/dev/null
}

# Create a private temporary directory with strict 0700 permissions.
secure_mktemp_dir() {
    local d
    d=$(umask 077 && mktemp -d)
    chmod 700 "$d"
    echo "$d"
}

# Enforce HTTPS (TLS 1.2+) and fail-closed HTTP status handling for all downloads.
curl_https() {
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 "$@"
}

is_valid_sha256() {
    [[ "${1:-}" =~ ^[0-9a-fA-F]{64}$ ]]
}

# Verify a local file against an expected 64-char hex SHA-256 digest (fail-closed).
verify_sha256() {
    local file_path="$1" expected_sha256="$2" label="${3:-$1}"
    local actual_sha256

    if [[ ! -f "$file_path" || ! -s "$file_path" ]]; then
        echo "Verification failed: downloaded file missing or empty for ${label}." >&2
        return 1
    fi
    if ! is_valid_sha256 "$expected_sha256"; then
        echo "Verification failed: invalid or missing SHA-256 digest for ${label} ('${expected_sha256}')." >&2
        return 1
    fi

    actual_sha256=$(sha256sum "$file_path" | awk '{print tolower($1)}')
    if [[ "$actual_sha256" != "${expected_sha256,,}" ]]; then
        echo "SHA-256 checksum mismatch for ${label}!" >&2
        echo "  Expected: ${expected_sha256,,}" >&2
        echo "  Actual:   ${actual_sha256}" >&2
        return 1
    fi
    return 0
}

# Extract a 64-char hex SHA-256 digest for target_name from a .sha256 or SHASUMS256 file.
# Supports both standalone single-hash .sha256 sidecars and standard sha256sum lists.
extract_sha256_from_sums() {
    local sums_file="$1" target_name="$2"
    local clean_sums line_count single_hash target_base

    [[ -f "$sums_file" && -s "$sums_file" ]] || return 1
    clean_sums=$(tr -d '\r' < "$sums_file")

    # Standalone .sha256 sidecar containing only a single hex digest.
    line_count=$(printf '%s\n' "$clean_sums" | awk 'NF > 0 {c++} END {print c+0}')
    if [[ "$line_count" -eq 1 ]]; then
        single_hash=$(printf '%s\n' "$clean_sums" | sed -n 's/^[[:space:]]*\([0-9a-fA-F]\{64\}\)[[:space:]]*$/\1/p')
        if is_valid_sha256 "$single_hash"; then
            echo "${single_hash,,}"
            return 0
        fi
    fi

    target_base=$(basename "$target_name")
    local matched
    matched=$(printf '%s\n' "$clean_sums" | awk -v t="$target_name" -v b="$target_base" '
        $1 ~ /^[0-9a-fA-F]+$/ && length($1) == 64 && NF >= 2 {
            hash = tolower($1)
            fname = $0
            sub(/^[[:space:]]*[0-9a-fA-F]+[[:space:]]+\*?/, "", fname)
            sub(/[[:space:]]+$/, "", fname)
            sub(/^\.\//, "", fname)
            fbase = fname
            sub(/^.*\//, "", fbase)
            if (fname == t || fname == b || fbase == b) {
                print hash
                exit 0
            }
        }
    ')

    if is_valid_sha256 "$matched"; then
        echo "$matched"
        return 0
    fi
    return 1
}

verify_sha256_from_sums() {
    local file_path="$1" sums_file="$2" target_name="$3" label="${4:-$target_name}"
    local expected_sha256

    if ! expected_sha256=$(extract_sha256_from_sums "$sums_file" "$target_name"); then
        echo "Verification failed: could not find SHA-256 entry for '${target_name}' in checksum file for ${label}." >&2
        return 1
    fi
    verify_sha256 "$file_path" "$expected_sha256" "$label"
}

# Parse top-level "assets": [...] from a GitHub Release API JSON file without jq.
# Outputs tab-separated lines: <asset_name>\t<digest>\t<browser_download_url>
parse_github_release_assets() {
    local json_file="$1"
    awk '
    BEGIN {
        root_depth = 0; in_assets = 0; arr_depth = 0; obj_depth = 0
        in_str = 0; esc = 0; tok = ""; key = ""; got_colon = 0
        name = ""; digest = ""; url = ""
    }
    {
        line = $0
        n = length(line)
        for (i = 1; i <= n; i++) {
            c = substr(line, i, 1)
            if (in_str) {
                if (esc) { tok = tok c; esc = 0 }
                else if (c == "\\") { tok = tok c; esc = 1 }
                else if (c == "\"") {
                    in_str = 0
                    if (!in_assets && root_depth == 1) {
                        if (!got_colon) key = tok
                        else { key = ""; got_colon = 0 }
                    } else if (in_assets && obj_depth == 1) {
                        if (!got_colon) { key = tok }
                        else {
                            if (key == "name") name = tok
                            else if (key == "digest") digest = tok
                            else if (key == "browser_download_url") url = tok
                            key = ""; got_colon = 0
                        }
                    }
                    tok = ""
                } else { tok = tok c }
                continue
            }
            if (c == "\"") { in_str = 1; tok = ""; continue }
            if (c == ":") {
                if (in_assets && obj_depth == 1 && key != "") got_colon = 1
                else if (!in_assets && root_depth == 1 && key == "assets") got_colon = 1
                continue
            }
            if (c == "[") {
                if (!in_assets && root_depth == 1 && key == "assets" && got_colon) {
                    in_assets = 1; arr_depth = 1; key = ""; got_colon = 0
                } else if (in_assets) { arr_depth++ }
                continue
            }
            if (c == "]") {
                if (in_assets) { arr_depth--; if (arr_depth == 0) in_assets = 0 }
                continue
            }
            if (c == "{") {
                if (!in_assets) { root_depth++ }
                else if (arr_depth == 1) {
                    obj_depth++
                    if (obj_depth == 1) { name = ""; digest = ""; url = ""; key = ""; got_colon = 0 }
                } else if (obj_depth >= 1) { obj_depth++ }
                continue
            }
            if (c == "}") {
                if (!in_assets) { if (root_depth > 0) root_depth-- }
                else if (obj_depth >= 1) {
                    if (obj_depth == 1 && name != "") printf "%s\t%s\t%s\n", name, digest, url
                    obj_depth--
                }
                continue
            }
            if (c == ",") {
                if (!in_assets && root_depth == 1) { key = ""; got_colon = 0 }
                else if (in_assets && obj_depth == 1) { key = ""; got_colon = 0 }
                continue
            }
            if (c !~ /[ \t\r\n]/) {
                if (!in_assets && root_depth == 1 && got_colon) { key = ""; got_colon = 0 }
                else if (in_assets && obj_depth == 1 && got_colon) { key = ""; got_colon = 0 }
            }
        }
    }
    ' "$json_file"
}

# Resolve expected SHA-256 from GitHub release metadata JSON or checksum sidecar URLs.
resolve_github_release_sha256() {
    local tmp_dir="$1" repo="$2" tag="$3" download_url="$4" candidate_names="$5"
    local sha="" sidecar_url sidecar_file candidate

    # 1. Direct sidecar alongside the download URL (.sha256 / .sha256sum)
    for sidecar_url in "${download_url}.sha256" "${download_url}.sha256sum"; do
        sidecar_file="${tmp_dir}/sidecar.sha256"
        if curl_https "$sidecar_url" -o "$sidecar_file" 2>/dev/null; then
            for candidate in $candidate_names; do
                if sha=$(extract_sha256_from_sums "$sidecar_file" "$candidate" 2>/dev/null); then
                    echo "$sha"
                    return 0
                fi
            done
        fi
    done

    # 2. GitHub Releases API asset digest ("digest": "sha256:...") or checksums asset
    if [[ -n "$tag" ]]; then
        local release_json="${tmp_dir}/release.json"
        if curl_https "https://api.github.com/repos/${repo}/releases/tags/${tag}" -o "$release_json" 2>/dev/null; then
            local assets_tsv
            assets_tsv=$(parse_github_release_assets "$release_json")

            for candidate in $candidate_names; do
                local raw_digest
                raw_digest=$(printf '%s\n' "$assets_tsv" | awk -F'\t' -v target="$candidate" '$1 == target {print $2; exit}')
                if [[ "$raw_digest" =~ ^sha256:([0-9a-fA-F]{64})$ ]]; then
                    echo "${BASH_REMATCH[1],,}"
                    return 0
                fi
            done

            local sums_url sums_file="${tmp_dir}/release_sums.txt"
            local sums_asset
            for sums_asset in "${candidate_names%% *}.sha256" "${candidate_names%% *}.sha256sum" "SHASUMS256.txt" "SHA256SUMS" "SHA256SUMS.txt" "checksums.txt" "checksums.sha256"; do
                sums_url=$(printf '%s\n' "$assets_tsv" | awk -F'\t' -v target="$sums_asset" '$1 == target {print $3; exit}')
                if [[ -n "$sums_url" ]] && curl_https "$sums_url" -o "$sums_file" 2>/dev/null; then
                    for candidate in $candidate_names; do
                        if sha=$(extract_sha256_from_sums "$sums_file" "$candidate" 2>/dev/null); then
                            echo "$sha"
                            return 0
                        fi
                    done
                fi
            done
        fi
    fi

    return 1
}

# Download a GitHub release asset to a private temp file, fail-closed verify SHA-256,
# and move it to dest_file.
download_and_verify_github_asset() {
    local repo="$1" tag="$2" artifact="$3" dest_file="$4" checksum_override="${5:-}" label="${6:-$artifact}"
    local url="https://github.com/${repo}/releases/download/${tag}/${artifact}"

    (
        local tmp_dir tmp_file upstream_sha="" expected_sha=""
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        tmp_file="${tmp_dir}/${artifact}"

        if ! curl_https "$url" -o "$tmp_file"; then
            echo "Download failed for ${label} (${url})." >&2
            exit 1
        fi

        upstream_sha=$(resolve_github_release_sha256 "$tmp_dir" "$repo" "$tag" "$url" "$artifact" || true)

        if [[ -n "$checksum_override" ]]; then
            if ! is_valid_sha256 "$checksum_override"; then
                echo "Invalid --verify-checksum value '${checksum_override}' for ${label}." >&2
                exit 1
            fi
            if [[ -n "$upstream_sha" && "${checksum_override,,}" != "${upstream_sha,,}" ]]; then
                echo "Provided --verify-checksum (${checksum_override,,}) disagrees with upstream digest (${upstream_sha,,}) for ${label}!" >&2
                exit 1
            fi
            expected_sha="${checksum_override,,}"
        elif [[ -n "$upstream_sha" ]]; then
            expected_sha="${upstream_sha,,}"
        else
            echo "ABORT: No published SHA-256 checksum or GitHub release asset digest found for ${label} (${repo}@${tag})." >&2
            echo "Refusing to install unverified remote binary. Pass --verify-checksum <sha256> to verify explicitly." >&2
            exit 1
        fi

        verify_sha256 "$tmp_file" "$expected_sha" "$label"
        mv -f "$tmp_file" "$dest_file"
    )
}

# Download a GitHub release tarball (preferring release asset if present, else tag archive),
# fail-closed verify SHA-256, and move it to dest_tarball.
download_and_verify_github_tarball() {
    local repo="$1" tag="$2" dest_tarball="$3" checksum_override="${4:-}" label="${5:-$repo@$tag}"

    (
        local tmp_dir tmp_tar release_json="" asset_url="" asset_name="" asset_digest=""
        local upstream_sha="" expected_sha="" candidate_names=""
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        tmp_tar="${tmp_dir}/release.tar.gz"
        release_json="${tmp_dir}/release.json"

        if curl_https "https://api.github.com/repos/${repo}/releases/tags/${tag}" -o "$release_json" 2>/dev/null; then
            local assets_tsv
            assets_tsv=$(parse_github_release_assets "$release_json")
            # Prefer a release .tar.gz asset if published (carries GitHub asset digest/checksums)
            local first_tar
            first_tar=$(printf '%s\n' "$assets_tsv" | awk -F'\t' '$1 ~ /\.tar\.gz$/ {print; exit}')
            if [[ -n "$first_tar" ]]; then
                asset_name=$(printf '%s' "$first_tar" | cut -f1)
                asset_digest=$(printf '%s' "$first_tar" | cut -f2)
                asset_url=$(printf '%s' "$first_tar" | cut -f3)
            fi
        fi

        local download_url
        if [[ -n "$asset_url" ]]; then
            download_url="$asset_url"
            candidate_names="${asset_name} ${tag}.tar.gz"
        else
            download_url="https://github.com/${repo}/archive/refs/tags/${tag}.tar.gz"
            candidate_names="${tag}.tar.gz ${repo##*/}-${tag}.tar.gz ${repo##*/}-${tag#v}.tar.gz"
        fi

        if ! curl_https "$download_url" -o "$tmp_tar"; then
            echo "Download failed for ${label} (${download_url})." >&2
            exit 1
        fi

        if [[ "$asset_digest" =~ ^sha256:([0-9a-fA-F]{64})$ ]]; then
            upstream_sha="${BASH_REMATCH[1],,}"
        else
            upstream_sha=$(resolve_github_release_sha256 "$tmp_dir" "$repo" "$tag" "$download_url" "$candidate_names" || true)
        fi

        if [[ -n "$checksum_override" ]]; then
            if ! is_valid_sha256 "$checksum_override"; then
                echo "Invalid --verify-checksum value '${checksum_override}' for ${label}." >&2
                exit 1
            fi
            if [[ -n "$upstream_sha" && "${checksum_override,,}" != "${upstream_sha,,}" ]]; then
                echo "Provided --verify-checksum (${checksum_override,,}) disagrees with upstream digest (${upstream_sha,,}) for ${label}!" >&2
                exit 1
            fi
            expected_sha="${checksum_override,,}"
        elif [[ -n "$upstream_sha" ]]; then
            expected_sha="${upstream_sha,,}"
        else
            echo "ABORT: No published SHA-256 checksum or GitHub release asset digest found for ${label} (${download_url})." >&2
            echo "Refusing to extract unverified remote archive. Pass --verify-checksum <sha256> to verify explicitly." >&2
            exit 1
        fi

        verify_sha256 "$tmp_tar" "$expected_sha" "$label"
        mv -f "$tmp_tar" "$dest_tarball"
    )
}

# Install Rust via verified rustup-init binary + rustup-init.sha256 (never curl | sh).
install_rustup() {
    local arch rust_target
    arch=$(uname -m)
    case "$arch" in
        x86_64)  rust_target="x86_64-unknown-linux-gnu" ;;
        aarch64) rust_target="aarch64-unknown-linux-gnu" ;;
        riscv64) rust_target="riscv64gc-unknown-linux-gnu" ;;
        *)
            echo "Unsupported architecture for rustup: ${arch}" >&2
            return 1 ;;
    esac

    (
        local tmp_dir base_url
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        base_url="https://static.rust-lang.org/rustup/dist/${rust_target}"

        curl_https "${base_url}/rustup-init" -o "${tmp_dir}/rustup-init"
        curl_https "${base_url}/rustup-init.sha256" -o "${tmp_dir}/rustup-init.sha256"
        verify_sha256_from_sums "${tmp_dir}/rustup-init" "${tmp_dir}/rustup-init.sha256" "rustup-init" "rustup-init (${rust_target})"

        chmod 0700 "${tmp_dir}/rustup-init"
        "${tmp_dir}/rustup-init" -y
    )
}

# Verify a GPG armored key downloaded to a temp file and install keyring to dest_keyring.
install_verified_gpg_keyring() {
    local key_url="$1" dest_keyring="$2" label="$3"
    (
        local tmp_dir raw_key tmp_keyring
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        raw_key="${tmp_dir}/repo.key"
        tmp_keyring="${tmp_dir}/repo.gpg"

        curl_https "$key_url" -o "$raw_key"
        if [[ ! -s "$raw_key" ]]; then
            echo "Downloaded GPG key for ${label} is empty." >&2
            exit 1
        fi
        gpg --dearmor --yes -o "$tmp_keyring" "$raw_key"
        if [[ ! -s "$tmp_keyring" ]] || ! gpg --no-default-keyring --keyring "$tmp_keyring" --list-keys >/dev/null 2>&1; then
            echo "Downloaded GPG key for ${label} failed OpenPGP keyring validation." >&2
            exit 1
        fi

        install -d -m 0755 "$(dirname "$dest_keyring")"
        install -m 0644 "$tmp_keyring" "$dest_keyring"
    )
}

latest_github_release() {
    local repo="$1" tag
    tag=$(curl_https "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1 || true)
    if [[ "$tag" =~ ^[A-Za-z0-9._+-]+$ ]]; then
        echo "$tag"
    else
        echo ""
    fi
}

ensure_curl() {
    if ! check_command curl; then
        apt-get update -qq >/dev/null 2>&1
        apt-get install -y -qq curl >/dev/null 2>&1
    fi
}

# Verify an auxiliary installer file (e.g., lib/migrate-data.php) against an explicit
# SHA-256 checksum or a published SHA256SUMS / .sha256 sidecar if present.
verify_remote_bootstrap_sha256() {
    local file_path="$1" rel_path="$2" configured_sha256="${3:-}" raw_base_url="${4:-https://raw.githubusercontent.com/skyportsh/installer/main}"

    if [[ -n "$configured_sha256" ]]; then
        verify_sha256 "$file_path" "$configured_sha256" "$rel_path"
        return $?
    fi

    (
        local tmp_dir sums_file
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        sums_file="${tmp_dir}/SHA256SUMS"

        if curl_https "${raw_base_url}/${rel_path}.sha256" -o "$sums_file" 2>/dev/null; then
            verify_sha256_from_sums "$file_path" "$sums_file" "$rel_path" "$rel_path"
            exit $?
        fi
        if curl_https "${raw_base_url}/SHA256SUMS" -o "$sums_file" 2>/dev/null; then
            verify_sha256_from_sums "$file_path" "$sums_file" "$rel_path" "$rel_path"
            exit $?
        fi
        if [[ "${SKYPORT_REQUIRE_CHECKSUMS:-0}" == "1" ]]; then
            echo "ABORT: SKYPORT_REQUIRE_CHECKSUMS=1 is set and no SHA-256 checksum was configured or published for ${rel_path}." >&2
            exit 1
        fi
        exit 0
    )
}

# ──────────────────────────────────────────────────────────────
#  Skyport Panel (Laravel for Rust) helpers, shared by install-panel.sh and update-panel.sh
# ──────────────────────────────────────────────────────────────

PANEL_REPO="skyportsh/panel"
PANEL_PORT=8000

# The release asset for this machine, such as skyport-panel-linux-x86_64.tar.gz.
panel_release_artifact() {
    case "$(uname -m)" in
        x86_64)        echo "skyport-panel-linux-x86_64.tar.gz" ;;
        aarch64|arm64) echo "skyport-panel-linux-aarch64.tar.gz" ;;
        *)
            echo "Unsupported architecture for Skyport Panel: $(uname -m) (supported: x86_64, aarch64)" >&2
            return 1 ;;
    esac
}

# Download a panel release, verify its SHA-256 (fail-closed) and unpack it into dest_dir.
# The tarball unpacks to skyport-panel/: the binary, public/, resources/views/, storage/,
# database/, .env.example and VERSION.
fetch_panel_release() {
    local tag="$1" dest_dir="$2" checksum="${3:-}"
    local artifact
    artifact=$(panel_release_artifact) || return 1
    (
        local tmp_dir tmp_tar
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        tmp_tar="${tmp_dir}/${artifact}"
        download_and_verify_github_asset "$PANEL_REPO" "$tag" "$artifact" "$tmp_tar" "$checksum" "Skyport Panel ${tag} (${artifact})"
        mkdir -p "$dest_dir"
        tar -xzf "$tmp_tar" --strip-components=1 --no-same-owner -C "$dest_dir"
        if [[ ! -x "$dest_dir/skyport-panel" ]]; then
            echo "The release ${tag} has no skyport-panel binary." >&2
            exit 1
        fi
    )
}

# Install Bun from the verified oven-sh/bun GitHub release (never curl | bash).
install_bun() {
    if check_command bun; then return 0; fi
    local bun_tag bun_asset
    bun_tag=$(latest_github_release "oven-sh/bun")
    if [[ -z "$bun_tag" ]]; then
        echo "Failed to resolve latest oven-sh/bun release tag from GitHub API." >&2
        return 1
    fi
    case "$(uname -m)" in
        x86_64)
            if grep -qiw avx2 /proc/cpuinfo 2>/dev/null; then
                bun_asset="bun-linux-x64.zip"
            else
                bun_asset="bun-linux-x64-baseline.zip"
            fi ;;
        aarch64|arm64) bun_asset="bun-linux-aarch64.zip" ;;
        *)
            echo "Unsupported architecture for Bun: $(uname -m)" >&2
            return 1 ;;
    esac
    (
        local tmp_dir base_url bun_bin
        tmp_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$tmp_dir"' EXIT
        base_url="https://github.com/oven-sh/bun/releases/download/${bun_tag}"
        curl_https "${base_url}/${bun_asset}" -o "${tmp_dir}/${bun_asset}"
        curl_https "${base_url}/SHASUMS256.txt" -o "${tmp_dir}/SHASUMS256.txt"
        verify_sha256_from_sums "${tmp_dir}/${bun_asset}" "${tmp_dir}/SHASUMS256.txt" "$bun_asset" "Bun ${bun_tag} (${bun_asset})"
        unzip -q -o "${tmp_dir}/${bun_asset}" -d "${tmp_dir}/extract"
        bun_bin="${tmp_dir}/extract/${bun_asset%.zip}/bun"
        [[ -f "$bun_bin" ]] || { echo "Extracted Bun binary not found at ${bun_bin}." >&2; exit 1; }
        install -m 0755 "$bun_bin" /usr/local/bin/bun
        ln -sf /usr/local/bin/bun /usr/local/bin/bunx
    )
}

# Build the panel from the main branch (bleeding edge) and lay it out like a release in dest_dir.
build_panel_from_source() {
    local dest_dir="$1"
    DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential pkg-config git unzip
    if ! check_command cargo; then
        install_rustup
        # shellcheck source=/dev/null
        source "$HOME/.cargo/env"
    fi
    install_bun
    (
        local build_dir version commit
        build_dir=$(secure_mktemp_dir)
        trap 'rm -rf -- "$build_dir"' EXIT
        git clone --depth 1 "https://github.com/${PANEL_REPO}.git" "$build_dir/src"
        cd "$build_dir/src" || exit 1
        rustup toolchain install
        cargo build --release --locked
        bun install --frozen-lockfile
        bun run build
        version=$(sed -n 's/^version = "\(.*\)"$/\1/p' Cargo.toml | head -n 1)
        commit=$(git rev-parse --short HEAD)
        mkdir -p "$dest_dir/resources"
        install -m 0755 target/release/skyport-panel "$dest_dir/skyport-panel"
        cp -R public "$dest_dir/public"
        rm -f "$dest_dir/public/hot"
        cp -R resources/views "$dest_dir/resources/views"
        git archive HEAD storage database/.gitignore | tar -x -C "$dest_dir"
        cp .env.example LICENSE "$dest_dir/"
        printf '%s-edge+%s\n' "$version" "$commit" > "$dest_dir/VERSION"
    )
}

# Set KEY=value in an .env file, replacing an existing (or commented-out) KEY line or appending
# one. Values with a line break or NUL are refused; anything but a plain value is double-quoted
# with \ " $ escaped, so it can't end the quotes or expand a variable.
set_env_value() {
    local file="$1" key="$2" value="$3" formatted
    if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
        echo "Refusing to write a line break into ${key}." >&2
        return 1
    fi
    if [[ "$value" =~ ^[A-Za-z0-9_./:@,+-]*$ ]]; then
        formatted="$value"
    else
        formatted="${value//\\/\\\\}"
        formatted="${formatted//\"/\\\"}"
        formatted="${formatted//\$/\\\$}"
        formatted="\"${formatted}\""
    fi
    local tmp
    tmp=$(umask 077 && mktemp "${file}.XXXXXX")
    SKYPORT_ENV_KEY="$key" SKYPORT_ENV_LINE="${key}=${formatted}" awk '
        BEGIN { key = ENVIRON["SKYPORT_ENV_KEY"]; line = ENVIRON["SKYPORT_ENV_LINE"]; done = 0 }
        {
            stripped = $0
            sub(/^[[:space:]]*#[[:space:]]*/, "", stripped)
            if (!done && index(stripped, key "=") == 1) { print line; done = 1; next }
            print
        }
        END { if (!done) print line }
    ' "$file" > "$tmp"
    chmod --reference="$file" "$tmp" 2>/dev/null || chmod 600 "$tmp"
    chown --reference="$file" "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$file"
}

# Run the panel binary in install_dir as the panel user.
panel_cmd() {
    local install_dir="$1" user="$2"; shift 2
    (cd "$install_dir" && runuser -u "$user" -- "$install_dir/skyport-panel" "$@")
}

# The panel runs as root-owned code; only .env, storage/ and database/ belong to the panel user.
set_panel_permissions() {
    local install_dir="$1" user="$2" group="$3"
    chown -R root:root "$install_dir"
    chmod -R u=rwX,go=rX "$install_dir"
    chmod 0755 "$install_dir/skyport-panel"
    chown -R "$user:$group" "$install_dir/storage" "$install_dir/database"
    find "$install_dir/storage" "$install_dir/database" -type d -exec chmod 0750 {} +
    find "$install_dir/storage" "$install_dir/database" -type f -exec chmod 0640 {} +
    if [[ -d "$install_dir/storage/backups" ]]; then
        find "$install_dir/storage/backups" -type d -exec chmod 0700 {} +
        find "$install_dir/storage/backups" -type f -exec chmod 0600 {} +
    fi
    if [[ -f "$install_dir/.env" ]]; then
        chown "$user:$group" "$install_dir/.env"
        chmod 0600 "$install_dir/.env"
    fi
}

# Write the panel's systemd units: the web server, the queue worker, and the scheduler run every minute by a timer.
# Removes the PHP panel's SSR unit, which the Rust panel doesn't need.
write_panel_services() {
    local install_dir="$1" user="$2" group="$3"
    systemctl disable --now skyport-ssr.service 2>/dev/null || true
    rm -f /etc/systemd/system/skyport-ssr.service
    systemctl disable --now skyport-scheduler.service 2>/dev/null || true

    cat > /etc/systemd/system/skyport-panel.service <<SERVICE
[Unit]
Description=Skyport Panel
After=network-online.target mysql.service mariadb.service postgresql.service
Wants=network-online.target

[Service]
User=${user}
Group=${group}
WorkingDirectory=${install_dir}
ExecStart=${install_dir}/skyport-panel serve --host 127.0.0.1 --port ${PANEL_PORT}
Restart=always
RestartSec=5
TimeoutStopSec=30
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
SERVICE

    cat > /etc/systemd/system/skyport-queue.service <<SERVICE
[Unit]
Description=Skyport Panel queue worker
After=network-online.target mysql.service mariadb.service postgresql.service skyport-panel.service
Wants=network-online.target

[Service]
User=${user}
Group=${group}
WorkingDirectory=${install_dir}
ExecStart=${install_dir}/skyport-panel queue:work --sleep=3
Restart=always
RestartSec=5
TimeoutStopSec=60
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
SERVICE

    cat > /etc/systemd/system/skyport-scheduler.service <<SERVICE
[Unit]
Description=Skyport Panel scheduler
After=network-online.target skyport-panel.service

[Service]
Type=oneshot
User=${user}
Group=${group}
WorkingDirectory=${install_dir}
ExecStart=${install_dir}/skyport-panel schedule:run
NoNewPrivileges=true
PrivateTmp=true
SERVICE

    cat > /etc/systemd/system/skyport-scheduler.timer <<TIMER
[Unit]
Description=Run the Skyport Panel scheduler every minute

[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER

    systemctl daemon-reload
    systemctl enable skyport-panel.service skyport-queue.service skyport-scheduler.timer
}

# Wait until the panel answers HTTP (any status: in production it only serves APP_URL's host).
wait_for_panel() {
    local _
    for _ in $(seq 1 30); do
        if curl -sS -o /dev/null "http://127.0.0.1:${PANEL_PORT}/up" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}
