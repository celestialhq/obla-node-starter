#!/usr/bin/env bash
# WARP Manager — Cloudflare WARP setup and management script
# obla-node-starter by celestialhq — based on remnawave-scripts by DigneZzZ (MIT)
# VERSION=1.0.0

# NB: this is an interactive, status-returning menu script. We deliberately do
# NOT use `set -e` (errexit): many functions return non-zero as a normal status
# (e.g. "already installed", "no update available"), and aborting on those would
# break the menu loop. We keep `set -E` (errtrace) so the ERR trap below can
# surface genuinely unexpected failures for diagnostics without exiting.
set -E
SCRIPT_VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Error handler for debugging (diagnostic only — never exits)
trap 'error_handler $? $LINENO "$BASH_COMMAND"' ERR

error_handler() {
    local exit_code=$1 line=$2 command=$3
    # Skip if exit code is 0
    [[ $exit_code -eq 0 ]] && return
    # Don't warn on commands that legitimately return non-zero as status.
    # Anchored on whole words / known helper prefixes to avoid over-silencing.
    case $command in
        grep*|*\ grep\ *|*\|*grep*) return ;;
        check_*|verify_*|is_*|*systemctl\ is-*) return ;;
        # A bare `return N` is a deliberate status hand-off, never a surprise
        # failure — predicate helpers use it to say "no".
        return|return\ *) return ;;
    esac
    echo -e "\033[1;31m[ERROR]\033[0m Command failed at line $line: $command (exit code: $exit_code)" >&2
}

# Script URL for updates
SCRIPT_URL="https://raw.githubusercontent.com/celestialhq/obla-node-starter/main/warp.sh"

# Handle @ prefix for consistency with other scripts
if [ $# -gt 0 ] && [ "$1" = "@" ]; then
    shift  
fi

if [ $# -gt 0 ]; then
    COMMAND="$1"
    shift
fi

# Parse arguments
FORCE_MODE=false
ASSUME_YES=false
while [[ $# -gt 0 ]]; do  
    key="$1"  
    case $key in  
        --force|-f)
            FORCE_MODE=true
            shift
        ;;
        --license|--license-key)
            # WARP+ license key for install-warp. `shift`-then-read avoids the
            # `shift 2` trap when the flag is the last arg (would re-loop forever);
            # the guarded second shift avoids a stderr warning when no value follows.
            shift
            WARP_LICENSE_KEY="$1"
            [ $# -gt 0 ] && shift
        ;;
        --license=*|--license-key=*)
            WARP_LICENSE_KEY="${key#*=}"
            shift
        ;;
        -y|--yes)
            # Skip the confirmation prompt of remove-warp.
            ASSUME_YES=true
            shift
        ;;
        -h|--help)
            COMMAND="help"
            shift
        ;;
        *)
            break
        ;;
    esac
done

# Map the documented --force/-f flag onto the variable the install gates read.
# Without this, `warp-manager install-warp --force` silently performed a NON-force install.
if [ "$FORCE_MODE" = true ]; then
    export FORCE_INSTALL=true
fi

# Configuration
WARP_CONFIG_FILE="/etc/wireguard/warp.conf"
WARP_ACCOUNT_FILE="/etc/wireguard/wgcf-account.toml"
WARP_XRAY_FILE="/etc/wireguard/warp-xray-outbound.json"
WARP_SOCKOPT_FILE="/etc/wireguard/warp-sockopt-outbound.json"
WARP_SERVICE="wg-quick@warp"
WGCF_BIN="/usr/local/bin/wgcf"
LOG_FILE="/var/log/warp-manager.log"

# Temporary-DNS state used while wgcf talks to Cloudflare. The backup name is
# warp-manager-specific so a foreign or stale /etc/resolv.conf.backup is never trusted
# (or clobbered) — it is always rewritten at setup and deleted after restore.
RESOLV_CONF="/etc/resolv.conf"
RESOLV_CONF_BACKUP="/etc/resolv.conf.warp-manager-backup"
RESOLVED_DROPIN_DIR="/etc/systemd/resolved.conf.d"
RESOLVED_TEMP_DROPIN="$RESOLVED_DROPIN_DIR/warp-manager-temp-dns.conf"
WARPMGR_TEMP_DNS_MODE=""   # "", "resolved" or "file" — what restore_dns must undo

# Watchdog for the host wg-quick@warp interface (used by the freedom+sockopt
# Xray variant and host tools): cron job that restarts the tunnel when the
# handshake goes stale or traffic stops flowing.
WARP_WATCHDOG_SCRIPT="/opt/warp-manager/warp-watchdog.sh"
WARP_WATCHDOG_CRON="/etc/cron.d/warp-manager-watchdog"
WARP_WATCHDOG_LOG="/var/log/warp-manager-watchdog.log"
WARP_WATCHDOG_STAMP="/run/warp-manager-watchdog.stamp"

# Pre-rename (legacy) locations from the upstream "wtm" tool. Removed on
# install/remove so the old and new watchdog never run side by side.
LEGACY_WATCHDOG_CRON="/etc/cron.d/wtm-warp-watchdog"      # legacy cron entry
LEGACY_WATCHDOG_SCRIPT="/opt/wtm/warp-watchdog.sh"        # legacy watchdog script
LEGACY_WATCHDOG_STAMP="/run/wtm-warp-watchdog.stamp"      # legacy stamp file
LEGACY_WATCHDOG_LOG="/var/log/wtm-warp-watchdog.log"      # legacy watchdog log
LEGACY_SCRIPT_BIN="/usr/local/bin/wtm"                    # legacy global command
LEGACY_SCRIPT_DIR="/opt/wtm"                              # legacy dir (removed only if empty)

# Constant Cloudflare WARP WireGuard peer public key (same for every account).
# Used when emitting a native Xray `wireguard` outbound. Source: official
# Project X WARP guide (xtls.github.io/en/document/level-2/warp.html).
WARP_PEER_PUBLIC_KEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
WARP_ENDPOINT="engage.cloudflareclient.com:2408"

# ===== DEPENDENCY CHECK =====

check_dependencies() {
    local missing_deps=()
    local deps=(curl wget)
    
    for cmd in "${deps[@]}"; do
        if ! command -v "$cmd" &>/dev/null; then
            missing_deps+=("$cmd")
        fi
    done
    
    if [[ ${#missing_deps[@]} -gt 0 ]]; then
        echo -e "\033[1;31m❌ Missing required dependencies: ${missing_deps[*]}\033[0m" >&2
        echo "Please install them first or run install command which will install them automatically."
        return 1
    fi
    return 0
}

# ===== COLOR SETUP =====

setup_colors() {
    if [[ -t 1 ]]; then
        # Terminal supports colors
        RED='\033[0;31m'
        GREEN='\033[0;32m'
        YELLOW='\033[0;33m'
        BLUE='\033[0;34m'
        MAGENTA='\033[0;35m'
        CYAN='\033[0;36m'
        WHITE='\033[0;37m'
        BOLD='\033[1m'
        DIM='\033[2m'
        NC='\033[0m' # No Color
    else
        # No colors for non-terminal output
        RED=''
        GREEN=''
        YELLOW=''
        BLUE=''
        MAGENTA=''
        CYAN=''
        WHITE=''
        BOLD=''
        DIM=''
        NC=''
    fi
}

# ===== UTILITY FUNCTIONS =====

print_banner() {
    clear
    echo -e "\033[1;36mWARP Manager v$SCRIPT_VERSION                \033[0m"
    echo
}

ok() {
    echo -e "\033[1;32m✅ $1\033[0m"
}

warn() {
    echo -e "\033[1;33m⚠️  $1\033[0m"
}

error() {
    echo -e "\033[1;31m❌ $1\033[0m"
}

info() {
    echo -e "\033[1;34mℹ️  $1\033[0m"
}

step() {
    echo -e "\033[1;37m🔧 $1\033[0m"
}

check_root() {
    if [ "$(id -u)" != "0" ]; then
        error "This script must be run as root"
        echo "Please run: sudo $0"
        exit 1
    fi
}

error_exit() {
    error "$1"
    exit 1
}

# Ask before a destructive action. -y/--yes (ASSUME_YES) skips the question;
# with no terminal to ask on, refuse rather than guess.
confirm_action() {
    local prompt="$1" reply
    [ "${ASSUME_YES:-false}" = "true" ] && return 0
    if [ ! -t 0 ]; then
        error "Refusing to continue without confirmation (no terminal) — re-run with --yes"
        return 1
    fi
    read -r -p "$(echo -e "\033[1;33m${prompt} [y/N]:\033[0m ")" reply
    case "$reply" in
        [Yy]|[Yy][Ee][Ss]) return 0 ;;
    esac
    echo "Cancelled"
    return 1
}

log_action() {
    local message="$1"
    if [[ -w "$(dirname "$LOG_FILE")" ]] || [[ -w "$LOG_FILE" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $message" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

# Open a file in the user's editor, falling back to whatever is installed.
# Avoids hard-coding `nano`, which is not guaranteed on minimal hosts.
edit_file() {
    local file="$1"
    local editor="${EDITOR:-}"
    if [ -z "$editor" ]; then
        editor=$(command -v nano || command -v vim || command -v vi || true)
    fi
    if [ -z "$editor" ]; then
        warn "No text editor found (set \$EDITOR or install nano/vi). File: $file"
        read -p "Press Enter to continue..."
        return 1
    fi
    "$editor" "$file"
}

# ===== USAGE FUNCTION =====

usage() {
    cat <<EOF
Usage: $(basename "$0") [@] <command> [options]

Installation:
    install-warp          Install Cloudflare WARP
    install-warp --license <KEY>   Install WARP and upgrade to WARP+
    install-warp-force    Force reinstall WARP

Service Control:
    start-warp            Start WARP service
    stop-warp             Stop WARP service
    restart-warp          Restart WARP service
    watchdog-on           Enable WARP interface watchdog (cron)
    watchdog-off          Disable WARP interface watchdog

Monitoring:
    status                Show WARP status
    test                  Test the WARP connection
    logs [warp]           View WARP service logs
    warp-memory           WARP memory diagnostic
    system-info           Show system information

WARP+:
    warp-plus <KEY>       Upgrade an installed WARP to WARP+ (license key)

Xray:
    regen-warp-xray       Rebuild Xray outbound + recompute reserved
    xray-examples         Show Xray config examples

Uninstallation:
    remove-warp           Uninstall WARP (asks first; --yes to skip)

Script Management:
    install-script        Install warp-manager globally
    uninstall-script      Remove global warp-manager
    self-update           Update to latest version
    check-updates         Check for updates
    version               Show version info

Options:
    --force, -f           Force operation
    --license <KEY>       WARP+ license key (with install-warp)
    --yes, -y             Do not ask for confirmation (remove-warp)
    --help, -h            Show this help
    --version, -v         Show version

Examples:
    $(basename "$0") @ install-warp --force
    $(basename "$0") install-warp --license 1a2b3c4d-5e6f7g8h-9i0j1k2l
    $(basename "$0") warp-plus 1a2b3c4d-5e6f7g8h-9i0j1k2l
    $(basename "$0") status
    $(basename "$0") test

Interactive mode:
    Run without arguments to enter interactive menu.

EOF
}

# ===== VERSION AND UPDATE FUNCTIONS =====

show_version() {
    echo -e "\033[1;37m🌐 WARP Manager\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
    echo -e "\033[38;5;250mVersion: \033[38;5;15m$SCRIPT_VERSION\033[0m"
    echo -e "\033[38;5;250mGitHub:  \033[38;5;15mhttps://github.com/celestialhq/obla-node-starter\033[0m"
    echo -e "\033[38;5;250mIssues:  \033[38;5;15mhttps://github.com/celestialhq/obla-node-starter/issues\033[0m"
    echo -e "\033[38;5;244mobla-node-starter by celestialhq — based on remnawave-scripts by DigneZzZ (MIT)\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
}

# Compare dotted numeric versions: 0 when $1 is strictly newer than $2.
# A plain string `!=` was used before, which treats "older" as "an update is
# available" — so a working copy ahead of the published one is told to
# downgrade, and self-update happily does it.
version_gt() {
    local a="$1" b="$2" i ai bi
    local -a va vb
    # Keep only the numeric core: 1.6.0-rc1 -> 1.6.0
    a="${a%%[!0-9.]*}"
    b="${b%%[!0-9.]*}"
    IFS='.' read -r -a va <<< "$a"
    IFS='.' read -r -a vb <<< "$b"
    for i in 0 1 2 3; do
        ai="${va[i]:-0}"
        bi="${vb[i]:-0}"
        case "$ai" in ''|*[!0-9]*) ai=0 ;; esac
        case "$bi" in ''|*[!0-9]*) bi=0 ;; esac
        [ "$ai" -gt "$bi" ] && return 0
        [ "$ai" -lt "$bi" ] && return 1
    done
    return 1
}

# Fetch the published version marker. Empty on any failure.
remote_warpmgr_version() {
    curl -fsSL "$SCRIPT_URL" 2>/dev/null | grep -m1 "^# VERSION=" | cut -d'=' -f2
}

check_for_updates() {
    info "Checking for updates..."
    # Use comment VERSION for grep-based detection (per project standard)
    local remote_script_version
    remote_script_version=$(remote_warpmgr_version)

    if [[ -z "$remote_script_version" ]]; then
        warn "Unable to check for updates (no internet connection or invalid URL)"
        return 1
    fi

    if version_gt "$remote_script_version" "$SCRIPT_VERSION"; then
        echo -e "\033[1;33m🆙 New version available: $remote_script_version (current: $SCRIPT_VERSION)\033[0m"
        echo -e "   Update with: \033[1;37mwarp-manager self-update\033[0m"
        return 0
    elif version_gt "$SCRIPT_VERSION" "$remote_script_version"; then
        # Running a working copy that has not been published yet.
        info "This build ($SCRIPT_VERSION) is ahead of the published $remote_script_version — nothing to update"
        return 1
    else
        ok "You are using the latest version ($SCRIPT_VERSION)"
        return 1
    fi
}

# Two-stage validated download+install of the warp-manager script.
# Never pipe `curl | install /dev/stdin`: without -f, curl returns 0 on HTTP
# 4xx/5xx and `install` happily writes the error body (or a truncated file) to
# the target and reports success — silently bricking the global `warp-manager`. Instead
# download to a temp file, validate it (shebang + embedded VERSION), install
# from the real file, then re-read the target to confirm the version changed.
# (Same hardening already used by remnanode.sh.)
download_and_install_warpmgr() {
    local target="/usr/local/bin/warp-manager"
    local tmp_file
    tmp_file=$(mktemp "${TMPDIR:-/tmp}/warp-manager.XXXXXX") || {
        error "Failed to create temporary file"
        return 1
    }

    if ! curl -fsSL "$SCRIPT_URL" -o "$tmp_file"; then
        error "Failed to download script from $SCRIPT_URL"
        rm -f "$tmp_file"
        return 1
    fi

    # Validate: must be a shell script (shebang) carrying a VERSION marker
    local new_version
    new_version=$(grep -m1 "^# VERSION=" "$tmp_file" 2>/dev/null | cut -d'=' -f2)
    if [ -z "$new_version" ] || ! head -n1 "$tmp_file" | grep -q '^#!'; then
        error "Downloaded file is not a valid warp-manager script — aborting update"
        rm -f "$tmp_file"
        return 1
    fi

    if ! bash -n "$tmp_file" 2>/dev/null; then
        error "Downloaded script has syntax errors — aborting update"
        rm -f "$tmp_file"
        return 1
    fi

    if ! install -m 755 "$tmp_file" "$target"; then
        error "Failed to install updated script to $target"
        rm -f "$tmp_file"
        return 1
    fi
    rm -f "$tmp_file"

    # Confirm the version on disk actually changed
    local installed_version
    installed_version=$(grep -m1 "^# VERSION=" "$target" 2>/dev/null | cut -d'=' -f2)
    if [ "$installed_version" != "$new_version" ]; then
        error "Update verification failed (expected v$new_version, got v${installed_version:-unknown})"
        return 1
    fi
    return 0
}

update_warpmgr_script() {
    info "Updating WARP Manager script..."
    if download_and_install_warpmgr; then
        ok "WARP Manager script updated successfully"
        return 0
    fi
    return 1
}

# Install `warp-manager` globally, preferring THIS file when it is newer than what is
# published. Running a local working copy used to fetch and install the older
# published script, silently downgrading the very tool just invoked.
install_warpmgr_best_available() {
    local script_path remote
    script_path="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null)"
    remote=$(remote_warpmgr_version)

    if [ -n "$script_path" ] && [ -f "$script_path" ] && [ -n "$remote" ] && \
       version_gt "$SCRIPT_VERSION" "$remote"; then
        info "This file (v$SCRIPT_VERSION) is newer than the published v$remote — installing it as-is"
        if install -m 755 "$script_path" /usr/local/bin/warp-manager 2>/dev/null; then
            return 0
        fi
        warn "Could not install the local file — falling back to the published version"
    fi

    download_and_install_warpmgr
}

self_update() {
    if [[ "$(id -u)" != "0" ]]; then
        error "This operation requires root privileges"
        echo "Please run: sudo warp-manager self-update"
        exit 1
    fi

    local remote_script_version
    remote_script_version=$(remote_warpmgr_version)

    if [ -z "$remote_script_version" ]; then
        error_exit "Unable to download update (no internet connection)"
    fi

    if [ "$remote_script_version" = "$SCRIPT_VERSION" ]; then
        ok "You are already using the latest version ($SCRIPT_VERSION)"
        return 0
    fi

    # Never silently downgrade. Hitting `self-update` on a build that is ahead
    # of the repository used to overwrite it with the older published file.
    if ! version_gt "$remote_script_version" "$SCRIPT_VERSION"; then
        warn "The published version ($remote_script_version) is OLDER than this one ($SCRIPT_VERSION)"
        if [ "${FORCE_INSTALL:-false}" != "true" ]; then
            echo -e "\033[38;5;244m   Nothing to do. To install the older published version anyway:\033[0m"
            echo -e "\033[38;5;244m   $(basename "$0") self-update --force\033[0m"
            return 1
        fi
        warn "Downgrading to $remote_script_version because --force was given"
    else
        info "Updating from version $SCRIPT_VERSION to $remote_script_version..."
    fi

    if update_warpmgr_script; then
        ok "Successfully updated to version $remote_script_version"
        echo -e "\033[1;36mRestart warp-manager to use the new version\033[0m"
    else
        error_exit "Failed to update script"
    fi
}

# ===== SYSTEM DETECTION =====

detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS=$ID
        VERSION=$VERSION_ID
    elif type lsb_release >/dev/null 2>&1; then
        OS=$(lsb_release -si | tr '[:upper:]' '[:lower:]')
        VERSION=$(lsb_release -sr)
    else
        error_exit "Cannot detect operating system"
    fi
}

detect_arch() {
    ARCH=$(uname -m)
    case $ARCH in
        x86_64|amd64)
            ARCH="amd64"
            ;;
        aarch64|arm64)
            ARCH="arm64"
            ;;
        armv7l)
            ARCH="armv7"
            ;;
        *)
            error_exit "Unsupported architecture: $ARCH"
            ;;
    esac
}

# ===== PACKAGE MANAGEMENT =====

update_packages() {
    info "Refreshing package metadata..."
    # IMPORTANT: only refresh repository metadata here — do NOT upgrade the whole
    # system. `apt update` already does metadata-only, but on RHEL/Fedora the verb
    # `yum/dnf update` is an alias of `upgrade` and would upgrade EVERY installed
    # package (kernel, glibc, ...) as a side effect of installing WARP.
    # The correct metadata-only equivalent is `makecache`. A metadata refresh
    # failure is non-fatal: the subsequent `install` will refresh lazily anyway.
    case $OS in
        ubuntu|debian)
            apt update -qq >/dev/null 2>&1 || warn "Package metadata refresh reported an error (continuing)"
            ;;
        centos|rhel|rocky|almalinux)
            yum makecache >/dev/null 2>&1 || warn "Package metadata refresh reported an error (continuing)"
            ;;
        fedora)
            dnf makecache >/dev/null 2>&1 || warn "Package metadata refresh reported an error (continuing)"
            ;;
        *)
            error_exit "Unsupported OS: $OS"
            ;;
    esac
    ok "Package metadata refreshed"
}

install_package() {
    local packages=("$@")
    info "Installing ${packages[*]}..."
    case $OS in
        ubuntu|debian)
            apt install -y "${packages[@]}" >/dev/null 2>&1 || error_exit "Failed to install ${packages[*]}"
            ;;
        centos|rhel|rocky|almalinux)
            yum install -y "${packages[@]}" >/dev/null 2>&1 || error_exit "Failed to install ${packages[*]}"
            ;;
        fedora)
            dnf install -y "${packages[@]}" >/dev/null 2>&1 || error_exit "Failed to install ${packages[*]}"
            ;;
        *)
            error_exit "Unsupported OS: $OS"
            ;;
    esac
    ok "${packages[*]} installed"
}

# ===== DNS MANAGEMENT =====

# Does the host have an IPv4 default route? On an IPv6-only host the old
# temporary resolvers (1.1.1.1 / 8.8.8.8) were unreachable — DNS was dead for
# the whole install.
host_has_ipv4_route() {
    ip -4 route show default 2>/dev/null | grep -q .
}

# Public resolvers in the order the host can actually reach them. glibc reads
# at most 3 nameserver lines, so the first three must be usable.
temporary_dns_servers() {
    if host_has_ipv4_route; then
        echo "1.1.1.1 8.8.8.8 2606:4700:4700::1111 2001:4860:4860::8888"
    else
        echo "2606:4700:4700::1111 2001:4860:4860::8888 1.1.1.1 8.8.8.8"
    fi
}

# Always take a FRESH, warp-manager-owned backup. The old code kept whatever
# /etc/resolv.conf.backup already existed — possibly another tool's file or a
# stale copy from an interrupted run — and later restored it.
backup_dns() {
    rm -f "$RESOLV_CONF_BACKUP"
    if [ -f "$RESOLV_CONF" ]; then
        cp "$RESOLV_CONF" "$RESOLV_CONF_BACKUP"
        ok "DNS configuration backed up"
    fi
}

setup_temporary_dns() {
    info "Setting up temporary DNS for installation..."
    local servers
    servers=$(temporary_dns_servers)

    # Check if systemd-resolved is active
    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        warn "systemd-resolved is active - configuring through systemd"
        mkdir -p "$RESOLVED_DROPIN_DIR"
        printf '[Resolve]\nDNS=%s\n' "$servers" > "$RESOLVED_TEMP_DROPIN"
        WARPMGR_TEMP_DNS_MODE="resolved"
        systemctl restart systemd-resolved
    else
        backup_dns
        WARPMGR_TEMP_DNS_MODE="file"
        # shellcheck disable=SC2086 # word-split the server list on purpose
        printf 'nameserver %s\n' $servers | head -n 3 > "$RESOLV_CONF"
    fi
    ok "Temporary DNS configured"
}

# Undo setup_temporary_dns. Idempotent: it only acts while a temporary DNS is
# in effect, so the EXIT/INT/TERM trap and the normal path can both call it.
restore_dns() {
    case "$WARPMGR_TEMP_DNS_MODE" in
        resolved)
            info "Restoring original DNS configuration..."
            rm -f "$RESOLVED_TEMP_DROPIN"
            systemctl restart systemd-resolved
            ;;
        file)
            info "Restoring original DNS configuration..."
            if [ -f "$RESOLV_CONF_BACKUP" ]; then
                cp "$RESOLV_CONF_BACKUP" "$RESOLV_CONF"
            else
                # There was no resolv.conf to begin with; the temporary one is
                # better than none, so leave it rather than delete DNS outright.
                warn "No original $RESOLV_CONF to restore — keeping the temporary resolvers"
            fi
            ;;
        *)
            return 0
            ;;
    esac
    rm -f "$RESOLV_CONF_BACKUP"
    WARPMGR_TEMP_DNS_MODE=""
    ok "DNS configuration restored"
}

# Restore DNS however install_warp ends: every error_exit path, Ctrl-C or a
# kill. Without it an early failure (GitHub API down, bad wgcf download) left
# the host on the temporary resolvers — or with no DNS at all on IPv6-only.
arm_dns_restore_trap() {
    trap 'restore_dns' EXIT
    trap 'restore_dns; trap - EXIT; exit 130' INT
    trap 'restore_dns; trap - EXIT; exit 143' TERM
}

disarm_dns_restore_trap() {
    trap - EXIT INT TERM
}

# ===== WARP FUNCTIONS =====

install_warp() {
    step "Installing Cloudflare WARP..."

    # Проверяем, установлен ли уже WARP (если не принудительная установка)
    if [ "${FORCE_INSTALL:-false}" != "true" ] && [ -f "$WARP_CONFIG_FILE" ]; then
        warn "WARP is already installed at $WARP_CONFIG_FILE"
        echo "Use '--force' flag to reinstall: bash $0 install-warp-force"
        return 1
    fi

    # Install WireGuard userspace tools + download helpers
    case $OS in
        ubuntu|debian)
            install_package wireguard-tools curl wget
            ;;
        centos|rhel|rocky|almalinux)
            # EPEL provides wireguard-tools on the Enterprise Linux family
            if ! rpm -q epel-release >/dev/null 2>&1; then
                install_package epel-release
            fi
            install_package wireguard-tools curl wget
            # On EL8 the WireGuard kernel module is NOT in-tree and is not
            # provided by EPEL — wg-quick@warp would fail to bring up the
            # interface. EL9+ ships the module in-kernel, so tools are enough.
            local el_major="${VERSION%%.*}"
            if [ "$el_major" = "8" ]; then
                info "EL8 detected — installing WireGuard kernel module from ELRepo..."
                if ! rpm -q elrepo-release >/dev/null 2>&1; then
                    install_package "https://www.elrepo.org/elrepo-release-8.el8.elrepo.noarch.rpm" || \
                        warn "Could not install elrepo-release; kmod-wireguard may be unavailable"
                fi
                install_package kmod-wireguard || \
                    warn "Could not install kmod-wireguard — the warp interface may fail to start on EL8"
            fi
            ;;
        fedora)
            install_package wireguard-tools curl wget
            ;;
    esac

    # Whatever happens from here on (error_exit, Ctrl-C, kill), put the host's
    # DNS back. Disarmed again once the install has restored it itself.
    arm_dns_restore_trap
    setup_temporary_dns

    # Create temp work directory up-front; download wgcf INTO it (not CWD).
    local WGCF_TEMP_DIR
    WGCF_TEMP_DIR=$(mktemp -d) || error_exit "Failed to create temporary directory"

    # Resolve latest wgcf release version
    info "Downloading wgcf..."
    local WGCF_RELEASE_URL="https://api.github.com/repos/ViRb3/wgcf/releases/latest"
    local WGCF_VERSION
    WGCF_VERSION=$(curl -fsSL "$WGCF_RELEASE_URL" 2>/dev/null | grep -o '"tag_name": "[^"]*' | cut -d'"' -f4)
    if [ -z "$WGCF_VERSION" ]; then
        rm -rf "$WGCF_TEMP_DIR"
        error_exit "Failed to get latest wgcf version (GitHub API unreachable?)"
    fi

    local WGCF_DOWNLOAD_URL="https://github.com/ViRb3/wgcf/releases/download/${WGCF_VERSION}/wgcf_${WGCF_VERSION#v}_linux_${ARCH}"
    local WGCF_BINARY="$WGCF_TEMP_DIR/wgcf"

    # Two-stage download with validation: a partial/empty/HTML download must not
    # become a broken /usr/local/bin/wgcf that fails later at register time.
    if ! curl -fsSL "$WGCF_DOWNLOAD_URL" -o "$WGCF_BINARY"; then
        rm -rf "$WGCF_TEMP_DIR"
        error_exit "Failed to download wgcf from $WGCF_DOWNLOAD_URL"
    fi
    if [ ! -s "$WGCF_BINARY" ]; then
        rm -rf "$WGCF_TEMP_DIR"
        error_exit "Downloaded wgcf binary is empty"
    fi
    chmod +x "$WGCF_BINARY"
    if ! "$WGCF_BINARY" --version >/dev/null 2>&1 && ! "$WGCF_BINARY" help >/dev/null 2>&1; then
        rm -rf "$WGCF_TEMP_DIR"
        error_exit "Downloaded wgcf binary is not executable on this platform"
    fi
    install -m 755 "$WGCF_BINARY" "$WGCF_BIN"
    ok "wgcf $WGCF_VERSION installed"

    # Register with Cloudflare WARP. Modern wgcf gates the Terms of Service
    # behind an interactive promptui widget that ignores piped stdin, so the
    # old `yes | wgcf register` no longer works — use --accept-tos. Cloudflare's
    # registration API also returns transient 5xx errors, so retry a few times.
    info "Registering with Cloudflare WARP..."
    local reg_ok=false attempt
    local reg_log="$WGCF_TEMP_DIR/register.log"
    for attempt in 1 2 3; do
        if ( cd "$WGCF_TEMP_DIR" && timeout 30 wgcf register --accept-tos ) >"$reg_log" 2>&1; then
            reg_ok=true
            break
        fi
        warn "WARP registration attempt $attempt failed, retrying in 3s..."
        sleep 3
    done
    if [ "$reg_ok" != true ]; then
        error "Failed to register with Cloudflare WARP after 3 attempts"
        [ -s "$reg_log" ] && tail -n 5 "$reg_log" | sed 's/^/   /'
        rm -rf "$WGCF_TEMP_DIR"
        error_exit "WARP registration failed (Cloudflare API may be temporarily unavailable)"
    fi

    # Optional WARP+ upgrade: if a license key was supplied (--license / env
    # WARP_LICENSE_KEY), apply it to the freshly-registered device BEFORE we
    # generate the profile, so the generated config already belongs to the
    # upgraded (WARP+) device.
    if [ -n "${WARP_LICENSE_KEY:-}" ]; then
        info "Applying WARP+ license..."
        warp_validate_license "$WARP_LICENSE_KEY" || warn "License key has an unusual format — trying anyway"
        if warp_apply_license "$WGCF_TEMP_DIR/wgcf-account.toml" "$WARP_LICENSE_KEY"; then
            ok "WARP+ license applied"
        else
            warn "WARP+ upgrade failed — continuing with the free account"
        fi
    fi

    if ! ( cd "$WGCF_TEMP_DIR" && wgcf generate ) >/dev/null 2>&1; then
        rm -rf "$WGCF_TEMP_DIR"
        error_exit "Failed to generate WARP configuration"
    fi

    # Configure WARP
    info "Configuring WARP..."
    local WGCF_PROFILE="$WGCF_TEMP_DIR/wgcf-profile.conf"
    if [ ! -f "$WGCF_PROFILE" ]; then
        rm -rf "$WGCF_TEMP_DIR"
        error_exit "WARP configuration file not found"
    fi

    # Adapt the profile for wg-quick BEFORE anything on disk is replaced, so
    # an abort here leaves an existing install untouched. Table = off is what
    # keeps wg-quick from making WARP the default route (and cutting SSH):
    # never install a profile that does not carry it.
    if ! warp_prepare_profile "$WGCF_PROFILE"; then
        rm -rf "$WGCF_TEMP_DIR"
        error_exit "Generated WARP profile has no 'Table = off' under [Interface] — refusing to install it"
    fi

    # Persist the account record first — generate_warp_xray_outbound reads it to
    # derive the PoP-specific `reserved` value from the registration's client_id.
    mkdir -p "$(dirname "$WARP_CONFIG_FILE")"
    if [ -f "$WGCF_TEMP_DIR/wgcf-account.toml" ]; then
        install -m 600 "$WGCF_TEMP_DIR/wgcf-account.toml" "$WARP_ACCOUNT_FILE"
    fi

    # Emit ready-to-paste Xray outbound snippets from the fresh credentials
    # BEFORE we strip/edit the profile for wg-quick.
    generate_warp_xray_outbound "$WGCF_PROFILE" "$WGCF_TEMP_DIR/wgcf-account.toml"
    generate_warp_sockopt_outbound

    # Handle IPv6: wgcf emits a single combined "Address = <v4>/32, <v6>/128"
    # line. Strip only the IPv6 token, never the whole line (which holds v4 too).
    if ! check_ipv6_support; then
        warn "IPv6 disabled - removing IPv6 address from config"
        sed -i -E 's#,[[:space:]]*[0-9A-Fa-f:]+/128##g' "$WGCF_PROFILE"
        sed -i -E '/^AllowedIPs/ s#,[[:space:]]*::/0##' "$WGCF_PROFILE"
    fi

    # Install configuration for wg-quick@warp
    mv "$WGCF_PROFILE" "$WARP_CONFIG_FILE"
    chmod 600 "$WARP_CONFIG_FILE"
    ok "WARP configuration installed"

    rm -rf "$WGCF_TEMP_DIR"

    # Enable and (re)start the service. `enable --now` is a no-op on a unit
    # that is already active, so a --force reinstall kept the OLD device's
    # key running while the files on disk described the new one — restart.
    systemctl enable "$WARP_SERVICE" >/dev/null 2>&1 || \
        warn "Could not enable $WARP_SERVICE for boot"
    if systemctl restart "$WARP_SERVICE" >/dev/null 2>&1; then
        ok "WARP service started ($WARP_SERVICE)"
    else
        warn "WARP service failed to start — check: journalctl -u $WARP_SERVICE"
    fi

    # Keep the host interface alive — the freedom+sockopt Xray variant and
    # host tools depend on it staying up.
    install_warp_watchdog

    restore_dns
    disarm_dns_restore_trap

    # Verify connection
    sleep 3
    if verify_warp_connection; then
        ok "WARP installation completed successfully"
    else
        warn "WARP installed but connection verification failed"
    fi

    if [ -n "${WARP_LICENSE_KEY:-}" ]; then
        info "Account type reported by Cloudflare: $(warp_account_status)"
    fi

    echo
    info "Xray outbound snippets written (paste one into your Xray config):"
    echo -e "\033[38;5;244m   A) $WARP_XRAY_FILE\033[0m"
    echo -e "\033[38;5;244m      native wireguard outbound — works anywhere, incl. Docker\033[0m"
    echo -e "\033[38;5;244m   B) $WARP_SOCKOPT_FILE\033[0m"
    echo -e "\033[38;5;244m      freedom + sockopt via host interface — fastest, Xray must\033[0m"
    echo -e "\033[38;5;244m      run on the host (or network_mode: host)\033[0m"
    echo -e "\033[38;5;244m   See 'XRay Configuration' menu for details.\033[0m"
}

# Adapt a wgcf profile for wg-quick@warp (the host-interface install path):
#  - drop DNS: wg-quick would hand it to resolvconf and take over host DNS;
#  - Table = off, right under [Interface]: without it wg-quick installs
#    AllowedIPs 0.0.0.0/0 as the DEFAULT ROUTE and cuts SSH. The old code
#    only inserted it after an `MTU =` line and never checked the result;
#  - loose rp_filter on the interface: with Table = off there is no route back
#    through `warp`, so strict rp_filter (the EL default) drops the replies.
#    `|| true` so a read-only /proc/sys can never fail the PostUp;
#  - keepalive so NAT state survives idle periods.
# awk rather than `sed -i …a`: portable, and one pass. Returns 1 unless the
# result carries exactly one `Table = off`, inside [Interface].
warp_prepare_profile() {
    local profile="$1"
    [ -f "$profile" ] || return 1
    awk '
        /^[ \t]*(DNS|Table|PersistentKeepalive)[ \t]*=/ { next }
        /^[ \t]*PostUp[ \t]*=.*rp_filter/ { next }
        { print }
        /^\[Interface\]/ {
            print "Table = off"
            print "PostUp = sysctl -q -w net.ipv4.conf.%i.rp_filter=2 || true"
        }
        /^Endpoint[ \t]*=/ { print "PersistentKeepalive = 25" }
    ' "$profile" > "$profile.warp-manager-tmp" || { rm -f "$profile.warp-manager-tmp"; return 1; }
    cat "$profile.warp-manager-tmp" > "$profile"
    rm -f "$profile.warp-manager-tmp"
    [ "$(grep -c '^Table = off$' "$profile")" = "1" ] || return 1
    awk '/^\[/ { sec = $0 } /^Table = off$/ && sec == "[Interface]" { found = 1 }
         END { exit !found }' "$profile"
}

# Derive the account-specific WARP `reserved` triplet so that specific
# Cloudflare PoPs (not just the generic anycast endpoint) accept the handshake.
# The 3 bytes are the base64-decoded `client_id` of the registration. wgcf's
# account.toml stores `device_id` + `access_token` but NOT `client_id`, so we
# ask the WARP API for the registration record and read it from there.
# Best-effort: prints "0, 0, 0" on any failure (the safe generic default).
compute_warp_reserved() {
    local account="${1:-$WARP_ACCOUNT_FILE}"
    local fallback="0, 0, 0"
    [ -f "$account" ] || { echo "$fallback"; return; }

    local device_id access_token
    device_id=$(grep -E '^[[:space:]]*device_id' "$account" | head -1 | \
        sed -E "s/^[^=]*=[[:space:]]*//; s/['\"]//g" | tr -d '[:space:]')
    access_token=$(grep -E '^[[:space:]]*access_token' "$account" | head -1 | \
        sed -E "s/^[^=]*=[[:space:]]*//; s/['\"]//g" | tr -d '[:space:]')
    [ -n "$device_id" ] && [ -n "$access_token" ] || { echo "$fallback"; return; }

    local resp client_id
    # The bearer token goes to curl through a config on stdin, never argv —
    # command lines are world-readable via /proc and `ps`.
    case "$access_token" in *[!A-Za-z0-9._~+/=-]*) echo "$fallback"; return;; esac
    resp=$(printf 'header = "Authorization: Bearer %s"\n' "$access_token" | \
        curl -fsS --max-time 10 --config - \
        -H 'User-Agent: okhttp/3.12.1' \
        -H 'CF-Client-Version: a-6.10-2158' \
        "https://api.cloudflareclient.com/v0a2158/reg/$device_id" 2>/dev/null) || {
        echo "$fallback"; return; }

    client_id=$(echo "$resp" | grep -o '"client_id"[[:space:]]*:[[:space:]]*"[^"]*"' | \
        head -1 | sed -E 's/.*:[[:space:]]*"([^"]*)".*/\1/')
    [ -n "$client_id" ] || { echo "$fallback"; return; }

    # client_id is base64 of exactly 3 bytes (4 chars) → decode to a decimal triplet.
    local b0 b1 b2 rest
    read -r b0 b1 b2 rest < <(printf '%s' "$client_id" | base64 -d 2>/dev/null | od -An -tu1)
    case "$b0$b1$b2" in
        ''|*[!0-9]*) echo "$fallback"; return;;
    esac
    echo "$b0, $b1, $b2"
}

# Build a native Xray `wireguard` outbound JSON from a wgcf profile.
# This is the modern, officially-recommended way to use WARP with Xray (>=1.6.5):
# Xray dials WARP directly, with no host wg-quick interface required.
generate_warp_xray_outbound() {
    local profile="$1"
    local account="${2:-$WARP_ACCOUNT_FILE}"
    [ -f "$profile" ] || return 1

    local secret v4 v6 addrs addr_json
    secret=$(grep -E '^PrivateKey' "$profile" | head -1 | sed -E 's/^PrivateKey[[:space:]]*=[[:space:]]*//' | tr -d '[:space:]')
    # Collect every address token across one or more Address lines, classify v4/v6.
    # NB: strip only spaces (tr -d ' '), never newlines — the tokens are one-per-line.
    addrs=$(grep -E '^Address' "$profile" | sed -E 's/^Address[[:space:]]*=[[:space:]]*//' | tr ',' '\n' | tr -d ' ')
    v4=$(echo "$addrs" | grep '\.' | head -1)
    v6=$(echo "$addrs" | grep ':' | head -1)

    if [ -n "$v6" ] && check_ipv6_support; then
        addr_json="\"$v4\", \"$v6\""
    else
        addr_json="\"$v4\""
    fi

    # reserved [0,0,0] works for the generic endpoint, but some Cloudflare PoPs
    # need the account-specific value (3 bytes from the registration client_id).
    # Compute it from the account record; fall back to [0,0,0] if the API is down.
    local reserved
    reserved=$(compute_warp_reserved "$account")

    # noKernelTun=true forces the userspace (gVisor) stack. With the default
    # (false) Xray only checks CAP_NET_ADMIN and then tries to create a kernel
    # TUN device + write rp_filter sysctls; in containers with a read-only
    # /proc/sys that write fails FATALLY (no runtime fallback to userspace),
    # taking the whole outbound down. Userspace works everywhere; on a bare
    # host you may flip it to false for kernel-TUN performance.
    # The snippet holds the private key: create it 0600 from the first byte.
    local old_umask
    old_umask=$(umask)
    umask 077
    cat > "$WARP_XRAY_FILE" <<EOF
{
  "tag": "warp",
  "protocol": "wireguard",
  "settings": {
    "secretKey": "$secret",
    "address": [$addr_json],
    "peers": [
      {
        "publicKey": "$WARP_PEER_PUBLIC_KEY",
        "endpoint": "$WARP_ENDPOINT",
        "allowedIPs": ["0.0.0.0/0", "::/0"]
      }
    ],
    "reserved": [$reserved],
    "mtu": 1280,
    "noKernelTun": true
  }
}
EOF
    umask "$old_umask"
    chmod 600 "$WARP_XRAY_FILE"
}

# Build the host-interface Xray outbound: freedom + sockopt bound to the
# wg-quick@warp interface (SO_BINDTODEVICE). Fastest variant (kernel
# WireGuard), but Xray must see the host's `warp` interface — bare-metal
# Xray or a container with network_mode: host. Needs no keys: the tunnel
# credentials live in the wg-quick config, not in Xray.
generate_warp_sockopt_outbound() {
    # Tag "warp" on purpose — same as the native variant, so every routing
    # example (outboundTag: "warp") works with either variant unchanged.
    # The two snippets are alternatives, never pasted together.
    # When IPv6 is unavailable the install strips the v6 address from the
    # warp interface, so "UseIP" would hand Xray AAAA answers it cannot route
    # through it — resolve to IPv4 only in that case.
    local strategy="UseIP"
    check_ipv6_support || strategy="UseIPv4"
    cat > "$WARP_SOCKOPT_FILE" <<EOF
{
  "tag": "warp",
  "protocol": "freedom",
  "settings": {
    "domainStrategy": "$strategy"
  },
  "streamSettings": {
    "sockopt": {
      "interface": "warp",
      "tcpFastOpen": true
    }
  }
}
EOF
    chmod 644 "$WARP_SOCKOPT_FILE"
}

# Cron-driven watchdog for wg-quick@warp: the host-interface variant is only
# as stable as the interface itself, so keep it alive automatically. Restarts
# the unit when it is inactive, the WireGuard handshake is missing/stale, or
# ICMP through the tunnel stops working — with a cooldown so a flapping
# Cloudflare endpoint cannot cause a restart storm.
install_warp_watchdog() {
    remove_legacy_warp_watchdog
    mkdir -p "$(dirname "$WARP_WATCHDOG_SCRIPT")"
    # Header is an UNQUOTED heredoc: paths/unit name interpolate from the
    # warp.sh constants above, so there is one source of truth. The body below
    # is a quoted heredoc — its $vars must stay literal.
    cat > "$WARP_WATCHDOG_SCRIPT" <<EOF
#!/usr/bin/env bash
# warp-manager WARP watchdog — restarts $WARP_SERVICE when the tunnel goes stale.
IFACE="warp"
SERVICE="$WARP_SERVICE"
HANDSHAKE_THRESHOLD=180   # seconds since last handshake => stale
RESTART_COOLDOWN=120      # min seconds between restarts
STAMP="$WARP_WATCHDOG_STAMP"
LOG="$WARP_WATCHDOG_LOG"
MAX_LOG_LINES=1000
EOF
    cat >> "$WARP_WATCHDOG_SCRIPT" <<'EOF'

# Trim the log once per run (not on every append)
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt "$MAX_LOG_LINES" ]; then
    tail -n "$MAX_LOG_LINES" "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

log() {
    echo "$(date '+%F %T') $*" >> "$LOG"
}

now=$(date +%s)
reason=""
if ! systemctl is-active --quiet "$SERVICE"; then
    reason="service inactive"
else
    hs=$(wg show "$IFACE" latest-handshakes 2>/dev/null | awk '{print $2; exit}')
    case "$hs" in
        ''|*[!0-9]*|0) reason="no handshake" ;;
        *)
            if [ $((now - hs)) -gt "$HANDSHAKE_THRESHOLD" ]; then
                reason="handshake stale ($((now - hs))s)"
            # Same HTTPS probe the rest of warp-manager uses; curl is a hard warp-manager
            # dependency, while ping may be absent and ICMP filtered
            elif ! curl -s --max-time 8 --interface "$IFACE" \
                    https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null \
                    | grep -qE 'warp=(on|plus)'; then
                reason="connectivity check via $IFACE failed"
            fi
            ;;
    esac
fi

[ -z "$reason" ] && exit 0

last=$(cat "$STAMP" 2>/dev/null)
case "$last" in ''|*[!0-9]*) last=0 ;; esac
if [ $((now - last)) -lt "$RESTART_COOLDOWN" ]; then
    log "SKIP ($reason) — cooldown"
    exit 0
fi

echo "$now" > "$STAMP"
if systemctl restart "$SERVICE" >/dev/null 2>&1; then
    log "RESTART ($reason) — ok"
else
    log "RESTART ($reason) — FAILED, check: journalctl -u $SERVICE"
fi
EOF
    chmod 755 "$WARP_WATCHDOG_SCRIPT"

    cat > "$WARP_WATCHDOG_CRON" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/5 * * * * root $WARP_WATCHDOG_SCRIPT
EOF
    chmod 644 "$WARP_WATCHDOG_CRON"

    # /etc/cron.d entries only run if a cron daemon is active (cron on
    # Debian/Ubuntu, crond on RHEL-family)
    if ! systemctl is-active --quiet cron 2>/dev/null && \
       ! systemctl is-active --quiet crond 2>/dev/null; then
        warn "No active cron daemon detected — watchdog will not run until cron/crond is started"
    fi
    ok "WARP watchdog enabled (cron: every 5 min, log: $WARP_WATCHDOG_LOG)"
}

# Remove the legacy (pre-rename) WARP watchdog so it cannot fight the new one.
remove_legacy_warp_watchdog() {
    pkill -f "$LEGACY_WATCHDOG_SCRIPT" 2>/dev/null || true
    rm -f "$LEGACY_WATCHDOG_CRON" "$LEGACY_WATCHDOG_SCRIPT" "$LEGACY_WATCHDOG_STAMP"
    rmdir "$LEGACY_SCRIPT_DIR" 2>/dev/null || true
}

remove_warp_watchdog() {
    local was_enabled=false
    warp_watchdog_enabled && was_enabled=true

    # Kill an in-flight run so it cannot restart the unit after removal
    pkill -f "$WARP_WATCHDOG_SCRIPT" 2>/dev/null || true

    # Keep $WARP_WATCHDOG_LOG — the restart history is diagnostic data;
    # uninstall_warp removes it explicitly.
    rm -f "$WARP_WATCHDOG_CRON" "$WARP_WATCHDOG_SCRIPT" "$WARP_WATCHDOG_STAMP"
    remove_legacy_warp_watchdog
    # The watchdog dir may hold nothing else — remove it only if empty
    rmdir "$(dirname "$WARP_WATCHDOG_SCRIPT")" 2>/dev/null || true

    if [ "$was_enabled" = true ]; then
        ok "WARP watchdog disabled"
    else
        info "WARP watchdog was not enabled — nothing to remove"
    fi
}

warp_watchdog_enabled() {
    [ -f "$WARP_WATCHDOG_CRON" ]
}

# Rebuild the Xray outbound for an EXISTING install — recomputes the
# account-specific `reserved` from the saved registration and rewrites
# $WARP_XRAY_FILE in place. Lets users fix a stale [0,0,0] without reinstalling.
regen_warp_xray_outbound() {
    if [ ! -f "$WARP_CONFIG_FILE" ]; then
        error "WARP is not installed ($WARP_CONFIG_FILE not found) — run: $0 install-warp"
        return 1
    fi
    step "Regenerating native Xray WARP outbound..."
    if ! generate_warp_xray_outbound "$WARP_CONFIG_FILE" "$WARP_ACCOUNT_FILE"; then
        error "Failed to regenerate Xray outbound"
        return 1
    fi
    local reserved
    reserved=$(grep -o '"reserved": \[[^]]*\]' "$WARP_XRAY_FILE" | head -1)
    ok "Xray outbound written to $WARP_XRAY_FILE"
    if [ "$reserved" = '"reserved": [0, 0, 0]' ]; then
        warn "reserved is still [0, 0, 0] — WARP API lookup failed or account record missing."
        warn "Generic endpoint still works; re-run later or reinstall to fetch the real value."
    else
        info "Computed account-specific ${reserved}"
    fi
}

# ── WARP+ (paid license) ──────────────────────────────────────────────────
# Cloudflare applies WARP+ to the REGISTERED DEVICE server-side: the local
# WireGuard config (keys, endpoint, reserved, addresses) does not change — only
# the speed cap on this device_id is lifted. So upgrading needs NO profile or
# Xray-outbound regeneration, and re-registration is NOT required (that would
# just burn another device slot of the key). We write license_key into the
# account record and run `wgcf update`, which pushes it to the existing device.

# Sanity-check a WARP+ license key. Canonical form is three 8-char groups
# separated by dashes. Only WARN on mismatch (never hard-reject a non-empty
# key) so a future Cloudflare format change cannot lock users out.
# Returns 0 = looks canonical, 1 = unusual shape, 2 = empty.
warp_validate_license() {
    local key="$1"
    [ -n "$key" ] || return 2
    printf '%s' "$key" | grep -qE '^[A-Za-z0-9]{8}-[A-Za-z0-9]{8}-[A-Za-z0-9]{8}$' || return 1
    return 0
}

# Set (or replace) license_key in a wgcf account.toml.
# The key is never spliced into a sed program (a `|`, `&` or `\` in it broke
# the replacement) — awk reads it from the environment. Characters that cannot
# live inside a TOML literal string are refused outright. Written in place
# (cat >) so the file keeps its 0600 mode.
warp_set_license() {
    local account="$1" key="$2"
    [ -f "$account" ] || return 1
    case "$key" in
        ''|*[!A-Za-z0-9_-]*)
            error "License key contains characters that are not allowed (only letters, digits and '-')"
            return 1
            ;;
    esac
    # umask 077: the temp copy holds the private key too.
    ( umask 077 && WARPMGR_LICENSE_KEY="$key" awk '
        /^[ \t]*license_key[ \t]*=/ { if (!done) print "license_key = \047" ENVIRON["WARPMGR_LICENSE_KEY"] "\047"; done = 1; next }
        { print }
        END { if (!done) print "license_key = \047" ENVIRON["WARPMGR_LICENSE_KEY"] "\047" }
    ' "$account" > "$account.warp-manager-tmp" ) || { rm -f "$account.warp-manager-tmp"; return 1; }
    cat "$account.warp-manager-tmp" > "$account"
    rm -f "$account.warp-manager-tmp"
}

# Write the key into $1 and push it to Cloudflare. If the push fails the
# account record is put back exactly as it was — otherwise it claimed a
# license the device never got.
warp_apply_license() {
    local account="$1" key="$2" backup
    [ -f "$account" ] || return 1
    backup="$account.warp-manager-prev"
    ( umask 077 && cp -p "$account" "$backup" ) || return 1
    if warp_set_license "$account" "$key" && warp_wgcf_update "$account"; then
        rm -f "$backup"
        return 0
    fi
    cat "$backup" > "$account"
    rm -f "$backup"
    return 1
}

# Push the account (incl. a changed license_key) to Cloudflare. Same transient
# 5xx retry policy as registration.
# NOTE: point wgcf at the account file with `--config` — the WGCF_ACCOUNT env var
# is NOT honoured by wgcf (v2.2.x); it silently falls back to ./wgcf-account.toml
# and fails with "no account detected". Same applies in warp_account_status.
warp_wgcf_update() {
    local account="$1" attempt
    command -v wgcf >/dev/null 2>&1 || return 127
    for attempt in 1 2 3; do
        if timeout 30 wgcf update --config "$account" >/dev/null 2>&1; then
            return 0
        fi
        warn "WARP+ update attempt $attempt failed, retrying in 3s..."
        sleep 3
    done
    return 1
}

# Best-effort account type: prints "WARP+", "Free" or "unknown". Time-boxed —
# `wgcf status` hits the Cloudflare API, so never let it hang the caller.
warp_account_status() {
    local account="${1:-$WARP_ACCOUNT_FILE}"
    [ -f "$account" ] || { echo "unknown"; return; }
    command -v wgcf >/dev/null 2>&1 || { echo "unknown"; return; }
    # 2>&1: wgcf prints its status table through its logger, which may go to
    # stderr — dropping stderr left nothing to parse.
    local out type
    out=$(timeout 8 wgcf status --config "$account" 2>&1) || { echo "unknown"; return; }
    [ -n "$out" ] || { echo "unknown"; return; }
    # Read the value of the "Account type" field exactly ("| Account type | limited |"
    # or "Account type: limited"). The old substring match counted `limited`
    # — a WARP+ account with a data quota — as Free.
    type=$(printf '%s\n' "$out" | awk '{
        l = tolower($0)
        if (l ~ /account[ _]?type/) {
            sub(/.*account[ _]?type[^a-z0-9]*/, "", l)
            split(l, f, /[^a-z0-9+_-]+/)
            print f[1]
            exit
        }
    }')
    case "$type" in
        free)                                  echo "Free" ;;
        limited|unlimited|team|plus|premium)   echo "WARP+" ;;
        *)                                     echo "unknown" ;;
    esac
}

# `warp-manager warp-plus <KEY>` — upgrade an already-installed WARP to WARP+ in place.
# Reads the key from $1 or $WARP_LICENSE_KEY. No profile/outbound regeneration
# (see note above); just update the device and bounce the tunnel.
apply_warp_plus() {
    local key="${1:-${WARP_LICENSE_KEY:-}}"

    if [ -z "$key" ]; then
        error "No WARP+ license key provided"
        echo "Usage: $(basename "$0") warp-plus <LICENSE-KEY>"
        return 1
    fi
    if ! command -v wgcf >/dev/null 2>&1; then
        error "wgcf not found — install WARP first: $(basename "$0") install-warp"
        return 1
    fi
    if [ ! -f "$WARP_ACCOUNT_FILE" ]; then
        error "WARP account record not found ($WARP_ACCOUNT_FILE)"
        echo "Reinstall with the license instead: $(basename "$0") install-warp-force --license $key"
        return 1
    fi

    warp_validate_license "$key" || warn "License key has an unusual format — trying anyway"

    step "Applying WARP+ license to existing device..."
    chmod 600 "$WARP_ACCOUNT_FILE"

    # Rolls the account record back if Cloudflare does not take the key.
    if ! warp_apply_license "$WARP_ACCOUNT_FILE" "$key"; then
        error "Failed to apply WARP+ license (Cloudflare API error or key rejected)"
        warn "The key may be exhausted (device limit reached) or no longer valid for wgcf devices."
        return 1
    fi
    ok "License pushed to Cloudflare device"

    # Same keys/endpoint → just bounce the tunnel so a fresh handshake picks up
    # the lifted quota. The native Xray wireguard outbound needs no restart.
    if systemctl is-active "$WARP_SERVICE" >/dev/null 2>&1 || systemctl is-enabled "$WARP_SERVICE" >/dev/null 2>&1; then
        if systemctl restart "$WARP_SERVICE" >/dev/null 2>&1; then
            ok "warp interface restarted"
        else
            warn "Could not restart $WARP_SERVICE — check: journalctl -u $WARP_SERVICE"
        fi
    fi

    local acct
    acct=$(warp_account_status "$WARP_ACCOUNT_FILE")
    info "Account type reported by Cloudflare: $acct"
    if [ "$acct" = "Free" ]; then
        warn "Cloudflare still reports a Free account — the key may not have applied."
    fi

    sleep 2
    if verify_warp_connection; then
        ok "WARP+ upgrade completed"
    else
        warn "Upgrade done, but connection check failed (interface may still be settling)"
    fi
}

check_ipv6_support() {
    sysctl net.ipv6.conf.all.disable_ipv6 2>/dev/null | grep -q ' = 0' && \
    sysctl net.ipv6.conf.default.disable_ipv6 2>/dev/null | grep -q ' = 0' && \
    ip -6 addr show scope global 2>/dev/null | grep -q 'inet6 '
}

verify_warp_connection() {
    # WARP+ accounts report warp=plus, free accounts warp=on.
    # $1 = max seconds (default 10); menu redraws pass a shorter budget.
    curl -s --connect-timeout 3 --max-time "${1:-10}" --interface warp https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -qE 'warp=(on|plus)'
}

uninstall_warp() {
    step "Uninstalling WARP..."

    # Remove watchdog first so cron cannot restart the unit mid-uninstall
    remove_warp_watchdog

    # Stop and disable service
    if systemctl is-active --quiet "$WARP_SERVICE" 2>/dev/null; then
        systemctl stop "$WARP_SERVICE" >/dev/null 2>&1
    fi
    if systemctl is-enabled --quiet "$WARP_SERVICE" 2>/dev/null; then
        systemctl disable "$WARP_SERVICE" >/dev/null 2>&1
    fi

    # Remove configuration, saved credentials, generated Xray snippets and
    # the watchdog restart history (kept by plain watchdog-off)
    rm -f "$WARP_CONFIG_FILE" "$WARP_ACCOUNT_FILE" "$WARP_XRAY_FILE" \
          "$WARP_SOCKOPT_FILE" "$WARP_WATCHDOG_LOG"

    # Remove wgcf binary
    if [ -f "$WGCF_BIN" ]; then
        rm -f "$WGCF_BIN"
    fi

    # Leftovers of the pre-rename (legacy) tool. The legacy command itself is
    # kept: it may still be in use for services this script does not manage.
    rm -f "$LEGACY_WATCHDOG_LOG"
    remove_legacy_warp_watchdog
    if [ -e "$LEGACY_SCRIPT_BIN" ]; then  # legacy
        info "The legacy $LEGACY_SCRIPT_BIN command was left in place; remove it yourself if you no longer need it"  # legacy
    fi

    ok "WARP uninstalled successfully"
}


get_service_memory() {
    local service="$1"
    local memory_kb
    
    # Специальная обработка для WARP через WireGuard
    if [ "$service" = "wg-quick@warp" ]; then
        # Проверим, активен ли интерфейс warp
        if ip link show warp >/dev/null 2>&1; then
            # Метод 1: Размер модуля wireguard из /proc/modules
            local wg_module_size=$(awk '/^wireguard/ {print $2}' /proc/modules 2>/dev/null)
            
            if [ -n "$wg_module_size" ] && [ "$wg_module_size" -gt 0 ] 2>/dev/null; then
                # Конвертируем байты в KB
                local wg_memory_kb=$((wg_module_size / 1024))
                
                # Добавляем оценку памяти для активных соединений
                local active_peers=$(wg show warp peers 2>/dev/null | wc -l 2>/dev/null || echo 0)
                if [ "$active_peers" -gt 0 ]; then
                    # Примерно 4KB на peer для состояния соединения
                    wg_memory_kb=$((wg_memory_kb + active_peers * 4))
                fi
                
                # Форматируем вывод
                if [ "$wg_memory_kb" -lt 1024 ]; then
                    echo "${wg_memory_kb}KB"
                else
                    local wg_memory_mb=$((wg_memory_kb / 1024))
                    echo "${wg_memory_mb}MB"
                fi
                return
            fi
            
            # Метод 2: Подсчет через kernel workers и интерфейс
            local wg_workers=$(ps aux | grep -c "\[wg-crypt-warp\]\|\[kworker.*wg-crypt-warp\]" 2>/dev/null || echo 0)
            local base_memory=64  # Базовая память для интерфейса
            
            if [ "$wg_workers" -gt 0 ]; then
                # Каждый worker добавляет примерно 8KB
                local total_kb=$((base_memory + wg_workers * 8))
                echo "${total_kb}KB"
                return
            fi
            
            # Метод 3: Проверка через /sys/class/net
            if [ -d "/sys/class/net/warp" ]; then
                # Интерфейс существует, но модуль не найден - минимальная оценка
                echo "~64KB"
                return
            fi
            
            echo "~32KB"
            return
        else
            echo "N/A"
            return
        fi
    fi
    
    # Обычная обработка для других сервисов
    if systemctl is-active --quiet "$service" 2>/dev/null; then
        # Попробуем через systemctl
        memory_kb=$(systemctl show "$service" --property=MemoryCurrent --value 2>/dev/null)
        if [ -n "$memory_kb" ] && [ "$memory_kb" != "[not set]" ] && [ "$memory_kb" != "0" ] && [ "$memory_kb" -gt 0 ] 2>/dev/null; then
            local memory_mb=$((memory_kb / 1024))
            echo "${memory_mb}MB"
            return
        fi
        
        # Попробуем через ps и pgrep
        local pids
        pids=$(pgrep -f "$service" 2>/dev/null)
        
        if [ -n "$pids" ]; then
            local total_memory=0
            for pid in $pids; do
                local mem=$(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ')
                if [ -n "$mem" ] && [ "$mem" -gt 0 ] 2>/dev/null; then
                    total_memory=$((total_memory + mem))
                fi
            done
            
            if [ "$total_memory" -gt 0 ]; then
                local memory_mb=$((total_memory / 1024))
                echo "${memory_mb}MB"
                return
            fi
        fi
    fi
    
    echo "N/A"
}

# running       — interface up and Cloudflare confirms traffic goes through WARP
# degraded      — interface up / unit active, but the trace probe fails
#                 (Start is a no-op here; restart or look at the handshake)
# installed     — configured, interface down (cleanly stopped)
# not_installed
# The probe gets a short budget: this runs on every menu redraw.
check_warp_status() {
    if [ -f "$WARP_CONFIG_FILE" ]; then
        local up=false
        # Проверяем состояние WireGuard интерфейса
        if ip link show warp >/dev/null 2>&1; then
            local warp_state
            warp_state=$(ip link show warp | grep -o "state [A-Z]*" | cut -d' ' -f2)
            if [ "$warp_state" = "UP" ] || [ "$warp_state" = "UNKNOWN" ]; then
                up=true
            fi
        # Fallback: проверяем через systemctl
        elif systemctl is-active --quiet "$WARP_SERVICE" 2>/dev/null; then
            up=true
        fi
        if [ "$up" != true ]; then
            echo "installed"
        elif verify_warp_connection 5; then
            echo "running"
        else
            echo "degraded"
        fi
    else
        echo "not_installed"
    fi
}

show_status() {
    print_banner
    
    # Show system info
    show_system_info
    
    echo -e "\033[1;37m🔍 Network Status:\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    echo
    
    # WARP Status
    local warp_status=$(check_warp_status)
    local warp_memory=""
    
    echo -e "\033[1;36m📡 WARP:\033[0m"
    case $warp_status in
        "running")
            warp_memory=$(get_service_memory "$WARP_SERVICE")
            ok "Active and working (Memory: $warp_memory)"
            echo -e "\033[38;5;250m   Interface: warp\033[0m"
            # Показываем информацию о WireGuard интерфейсе
            if ip link show warp >/dev/null 2>&1; then
                local warp_ip=$(ip addr show warp 2>/dev/null | grep 'inet ' | awk '{print $2}' | head -1)
                if [ -n "$warp_ip" ]; then
                    echo -e "\033[38;5;250m   Local IP: $warp_ip\033[0m"
                fi
            fi
            # Показываем основную информацию WireGuard (без приватного ключа)
            if command -v wg >/dev/null 2>&1; then
                wg show warp 2>/dev/null | grep -E "(endpoint|allowed ips|latest handshake)" | sed 's/^/   /' || true
            fi
            # Тип аккаунта (WARP+ / Free) — best-effort, ходит в Cloudflare API
            local warp_acct
            warp_acct=$(warp_account_status)
            [ "$warp_acct" != "unknown" ] && echo -e "\033[38;5;250m   Account: $warp_acct\033[0m"
            ;;
        "degraded")
            error "Interface is up, but traffic does not reach Cloudflare through it"
            if command -v wg >/dev/null 2>&1; then
                wg show warp 2>/dev/null | grep -E "(endpoint|latest handshake|transfer)" | sed 's/^/   /' || true
            fi
            echo -e "\033[38;5;244m   Try: $(basename "$0") restart-warp   Diagnose: $(basename "$0") test\033[0m"
            ;;
        "installed")
            warn "Installed but not running"
            ;;
        "not_installed")
            info "Not installed"
            ;;
    esac
    echo

}

show_logs() {
    local service="$1"
    case $service in
        warp)
            if systemctl is-active --quiet "$WARP_SERVICE" 2>/dev/null; then
                journalctl -u "$WARP_SERVICE" -f --no-pager
            else
                error "WARP service is not running"
            fi
            ;;
        *)
            error "Invalid service. Use: warp"
            ;;
    esac
}

# ===== SERVICE CONTROL FUNCTIONS =====

control_service() {
    local action="$1"
    local service_type="$2"
    
    case $service_type in
        warp)
            local service_name="$WARP_SERVICE"
            ;;
        *)
            error "Invalid service type: $service_type"
            return 1
            ;;
    esac

    
    # `start` on an already-active wg-quick@warp is a silent no-op — which is
    # exactly the degraded case (interface up, no traffic). Restart instead.
    if [ "$service_type" = "warp" ] && [ "$action" = "start" ] && \
       systemctl is-active --quiet "$service_name" 2>/dev/null && ! verify_warp_connection 5; then
        info "WARP is already up but not passing traffic — restarting it instead"
        action="restart"
    fi

    local past
    case $action in
        start)   past="started" ;;
        stop)    past="stopped" ;;
        restart) past="restarted" ;;
        *)       error "Invalid action: $action"; return 1 ;;
    esac

    # Report the real result of the systemctl operation instead of always
    # printing a green checkmark regardless of exit status.
    if systemctl "$action" "$service_name" >/dev/null 2>&1; then
        ok "$service_type service $past"
        # A deliberate stop would otherwise be silently undone by the
        # watchdog's next cron tick — tell the user how to keep it down.
        if [ "$action" = "stop" ] && [ "$service_type" = "warp" ] && warp_watchdog_enabled; then
            warn "WARP watchdog is enabled — it will restart the service within 5 minutes"
            echo -e "\033[38;5;244m   To keep WARP stopped: warp-manager watchdog-off\033[0m"
        fi
    else
        error "Failed to $action $service_type service ($service_name)"
        echo -e "\033[38;5;244m   Check logs: journalctl -u $service_name -n 20 --no-pager\033[0m"
        return 1
    fi
}

show_usage_examples() {
    print_banner
    echo -e "\033[1;37m📖 Usage Examples:\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    echo
    
    echo -e "\033[1;32m🚀 Quick Installation:\033[0m"
    echo -e "\033[38;5;250m   # Install WARP only\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager install-warp\033[0m"
    echo
    echo -e "\033[1;33m🔄 Force Installation (overwrite existing):\033[0m"
    echo -e "\033[38;5;250m   # Force reinstall WARP\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager install-warp-force\033[0m"
    echo
    
    echo -e "\033[1;32m⚙️ Service Management:\033[0m"
    echo -e "\033[38;5;250m   # Check status\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager status\033[0m"
    echo
    echo -e "\033[38;5;250m   # View live logs\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager logs warp\033[0m"
    echo
    echo -e "\033[38;5;250m   # Restart services\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager restart-warp\033[0m"
    echo
    
    echo -e "\033[1;32m🧪 Testing & Diagnostics:\033[0m"
    echo -e "\033[38;5;250m   # Test all connections\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager test\033[0m"
    echo
    echo -e "\033[38;5;250m   # WARP memory diagnostic\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager warp-memory\033[0m"
    echo
    echo -e "\033[38;5;250m   # Test WARP connection\033[0m"
    echo -e "\033[38;5;244m   curl --interface warp https://www.cloudflare.com/cdn-cgi/trace\033[0m"
    echo
    echo -e "\033[38;5;250m   # Check your IP through WARP\033[0m"
    echo -e "\033[38;5;244m   curl --interface warp https://ipinfo.io\033[0m"
    echo
    
    echo -e "\033[1;32m🔧 System Commands:\033[0m"
    echo -e "\033[38;5;250m   # WARP interface status\033[0m"
    echo -e "\033[38;5;244m   wg show warp\033[0m"
    echo
    
    echo -e "\033[1;32m🗑️ Uninstallation:\033[0m"
    echo -e "\033[38;5;250m   # Remove WARP only\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager remove-warp\033[0m"
    echo
    
    echo -e "\033[1;32m🔄 Updates & Version:\033[0m"
    echo -e "\033[38;5;250m   # Show current version\033[0m"
    echo -e "\033[38;5;244m   warp-manager version\033[0m"
    echo
    echo -e "\033[38;5;250m   # Check for updates\033[0m"
    echo -e "\033[38;5;244m   warp-manager check-updates\033[0m"
    echo
    echo -e "\033[38;5;250m   # Auto-update script\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager self-update\033[0m"
    echo
    
    echo -e "\033[1;32m⚙️ Script Installation:\033[0m"
    echo -e "\033[38;5;250m   # Install script globally (manual)\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager install-script\033[0m"
    echo
    echo -e "\033[38;5;250m   # Uninstall global script\033[0m"
    echo -e "\033[38;5;244m   sudo warp-manager uninstall-script\033[0m"
    echo
    echo -e "\033[38;5;214m   💡 Note: Script installs automatically when running any install command\033[0m"
    echo -e "\033[38;5;214m      This allows you to use 'warp-manager' command from anywhere\033[0m"
    echo
    
    echo -e "\033[1;32m❓ Help & Information:\033[0m"
    echo -e "\033[38;5;250m   # Show help\033[0m"
    echo -e "\033[38;5;244m   warp-manager help\033[0m"
    echo
    echo -e "\033[38;5;250m   # Show system information\033[0m"
    echo -e "\033[38;5;244m   warp-manager system-info\033[0m"
    echo
    echo -e "\033[38;5;250m   # Show WARP memory diagnostic\033[0m"
    echo -e "\033[38;5;244m   warp-manager warp-memory\033[0m"
    echo
    echo -e "\033[38;5;250m   # Show usage examples\033[0m"
    echo -e "\033[38;5;244m   warp-manager usage-examples\033[0m"
    echo
}

# Системная информация
show_system_info() {
    printf "\n${BLUE}═══════════════════════════════════════════════════════════════${NC}\n"
    printf "${BOLD}                         SYSTEM INFO                          ${NC}\n"
    printf "${BLUE}═══════════════════════════════════════════════════════════════${NC}\n\n"
    
    printf "${BOLD}${CYAN}OS:${NC} $(lsb_release -d 2>/dev/null | cut -f2 || uname -o)\n"
    printf "${BOLD}${CYAN}Kernel:${NC} $(uname -r)\n"
    printf "${BOLD}${CYAN}Arch:${NC} $(uname -m)\n"
    printf "${BOLD}${CYAN}CPU:${NC} $(grep 'model name' /proc/cpuinfo | head -1 | cut -d: -f2 | sed 's/^ *//')\n"
    printf "${BOLD}${CYAN}RAM:${NC} $(free -h | awk '/^Mem:/ {print $3"/"$2}')\n"
    printf "${BOLD}${CYAN}Uptime:${NC} $(uptime -p 2>/dev/null || uptime)\n"
    
    if command -v iptables >/dev/null 2>&1; then
        local rules=$(iptables -L | wc -l)
        printf "${BOLD}${CYAN}Firewall:${NC} $rules rules\n"
    fi
    
    local ip=$(curl -s4 ifconfig.me 2>/dev/null || echo "Unknown")
    printf "${BOLD}${CYAN}Public IP:${NC} $ip\n"
    
    printf "\n${DIM}Press Enter to continue...${NC}"
    read -r
}

# Функция помощи
show_help() {
    printf "\n${BLUE}═══════════════════════════════════════════════════════════════${NC}\n"
    printf "${BOLD}                           HELP                              ${NC}\n"
    printf "${BLUE}═══════════════════════════════════════════════════════════════${NC}\n\n"
    
    printf "${BOLD}${CYAN}About WARP:${NC}\n"
    printf "Cloudflare WARP is a VPN service that makes your internet safer.\n"
    printf "It encrypts traffic and can improve speed by routing through\n"
    printf "Cloudflare's global network.\n\n"
    
    printf "${BOLD}${CYAN}Quick Start:${NC}\n"
    printf "1. Choose 'WARP Menu' → 'Install WARP'\n"
    printf "2. Optionally upgrade with a WARP+ license key\n"
    printf "3. Test the connection from the main menu\n\n"

    printf "${BOLD}${CYAN}Auto Installation:${NC}\n"
    printf "Script automatically installs globally when you run any\n"
    printf "install command. This allows you to use ${GREEN}warp-manager${NC} from anywhere.\n\n"
    
    printf "${BOLD}${CYAN}Common Issues:${NC}\n"
    printf "• Run as root: ${GREEN}sudo warp-manager${NC}\n"
    printf "• Check logs if service fails to start\n"
    printf "• Disable conflicting VPNs\n\n"

    printf "${DIM}Press Enter to continue...${NC}"
    read -r
}

# Главное меню в стиле remnanode
# Map a service status string to an ANSI color escape (printed literally, then
# re-interpreted by `echo -e` at the call site).
status_color() {
    case "$1" in
        running)   echo "\033[1;32m" ;;
        installed) echo "\033[1;33m" ;;
        broken|degraded) echo "\033[1;31m" ;;
        *)         echo "\033[38;5;244m" ;;
    esac
}

# Render the WARP status block. Shared by every menu so the rendering lives in
# exactly one place. $1 = status string from check_warp_status.
render_warp_status_block() {
    local warp_status="$1" color
    color=$(status_color "$warp_status")
    case $warp_status in
        running)
            echo -e "${color}✅ RUNNING\033[0m"
            printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "Memory:" "$(get_service_memory "$WARP_SERVICE")"
            if wg show warp >/dev/null 2>&1; then
                printf "   \033[38;5;15m%-12s\033[0m \033[1;32m✅ Active\033[0m\n" "Interface:"
                local endpoint
                endpoint=$(wg show warp 2>/dev/null | grep "endpoint:" | awk '{print $2}')
                [ -n "$endpoint" ] && printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "Endpoint:" "$endpoint"
            else
                printf "   \033[38;5;15m%-12s\033[0m \033[1;31m❌ Not found\033[0m\n" "Interface:"
            fi
            if warp_watchdog_enabled; then
                printf "   \033[38;5;15m%-12s\033[0m \033[1;32m✅ Enabled\033[0m \033[38;5;250m(cron */5)\033[0m\n" "Watchdog:"
            else
                printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m⚪ Disabled (warp-manager watchdog-on)\033[0m\n" "Watchdog:"
            fi
            ;;
        installed)
            echo -e "${color}⚠️  INSTALLED BUT STOPPED\033[0m"
            # In the stopped state the watchdog matters most: it is about to
            # bring the service back up on its own.
            if warp_watchdog_enabled; then
                echo -e "\033[1;33m   Watchdog is enabled — will auto-restart within 5 min\033[0m"
                echo -e "\033[38;5;244m   (warp-manager watchdog-off to keep WARP stopped)\033[0m"
            fi
            echo -e "\033[38;5;244m   Use WARP menu to start service\033[0m"
            ;;
        degraded)
            echo -e "${color}❌ DEGRADED — interface up, no traffic through WARP\033[0m"
            local hs
            hs=$(wg show warp latest-handshakes 2>/dev/null | awk '{print $2; exit}')
            if [ -z "$hs" ] || [ "$hs" = "0" ]; then
                printf "   \033[38;5;15m%-12s\033[0m \033[1;31m❌ none\033[0m\n" "Handshake:"
            else
                printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%ss ago\033[0m\n" "Handshake:" "$(( $(date +%s) - hs ))"
            fi
            echo -e "\033[38;5;244m   Restart WARP (menu 4) or run: $(basename "$0") test\033[0m"
            ;;
        not_installed)
            echo -e "${color}📦 NOT INSTALLED\033[0m"
            echo -e "\033[38;5;244m   Cloudflare WARP is not installed\033[0m"
            ;;
    esac
}

show_main_menu() {
    clear
    echo -e "\033[1;37m🌐 WARP Manager\033[0m \033[38;5;244mv$SCRIPT_VERSION\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    echo

    # Статус сервиса
    local warp_status=$(check_warp_status)

    echo -e "\033[1;37m📡 WARP Status:\033[0m"
    render_warp_status_block "$warp_status"

    # Системная информация
    echo
    echo -e "\033[1;37m💾 System Info:\033[0m"
    local ram=$(free -h | awk '/^Mem:/ {print $3"/"$2}' 2>/dev/null || echo "N/A")
    local ip=$(curl -s4 --max-time 3 ifconfig.me 2>/dev/null || echo "Unknown")
    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "RAM Usage:" "$ram"
    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "Public IP:" "$ip"

    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    echo
    echo -e "\033[1;37m🛠️  Service Management:\033[0m"
    echo -e "   \033[38;5;15m1)\033[0m 📡 WARP Menu"
    echo
    echo -e "\033[1;37m📊 Monitoring & Tools:\033[0m"
    echo -e "   \033[38;5;15m2)\033[0m 🧪 Test Connections"
    echo -e "   \033[38;5;15m3)\033[0m 📋 View Logs"
    echo -e "   \033[38;5;15m4)\033[0m 💻 System Information"
    echo
    echo -e "\033[1;37m📖 Configuration:\033[0m"
    echo -e "   \033[38;5;15m5)\033[0m ⚙️  XRay Configuration"
    echo -e "   \033[38;5;15m6)\033[0m ❓ Help & Usage Examples"
    echo -e "   \033[38;5;15m7)\033[0m 🔄 Check Updates"
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    echo -e "\033[38;5;15m   0)\033[0m 🚪 Exit"
    echo

    # Подсказки в зависимости от состояния
    if [ "$warp_status" = "not_installed" ]; then
        echo -e "\033[1;34m💡 Tip: Start with WARP Menu (1) to install the service\033[0m"
    elif [ "$warp_status" = "running" ]; then
        echo -e "\033[1;34m💡 Tip: Test connections (2) to verify everything works correctly\033[0m"
    else
        echo -e "\033[1;34m💡 Tip: Use the WARP menu to start the installed service\033[0m"
    fi

    echo -e "\033[38;5;8mWARP Manager v$SCRIPT_VERSION • obla-node-starter\033[0m"
    echo
    read -p "$(echo -e "\033[1;37mSelect option [0-7]:\033[0m ")" choice
}

# Подменю WARP
show_warp_menu() {
    clear
    echo -e "\033[1;37m📡 WARP Management\033[0m \033[38;5;244mv$SCRIPT_VERSION\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
    echo
    
    local warp_status=$(check_warp_status)

    echo -e "\033[1;37m📡 WARP Status:\033[0m"
    render_warp_status_block "$warp_status"

    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
    echo
    echo -e "\033[1;37m🛠️  Installation & Management:\033[0m"
    echo -e "   \033[38;5;15m1)\033[0m 🛠️  Install WARP"
    echo -e "   \033[38;5;15m2)\033[0m ▶️  Start WARP"
    echo -e "   \033[38;5;15m3)\033[0m ⏹️  Stop WARP"
    echo -e "   \033[38;5;15m4)\033[0m 🔄 Restart WARP"
    echo -e "   \033[38;5;15m5)\033[0m 🗑️  Uninstall WARP"
    echo
    echo -e "\033[1;37m📊 Monitoring:\033[0m"
    echo -e "   \033[38;5;15m6)\033[0m 📊 Show detailed status"
    echo -e "   \033[38;5;15m7)\033[0m 📋 View logs"
    echo -e "   \033[38;5;15m8)\033[0m 🧪 Test WARP connection"
    echo
    echo -e "\033[1;37m⚙️  Configuration:\033[0m"
    echo -e "   \033[38;5;15m9)\033[0m 🚀 Upgrade to WARP+ (license key)"
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
    echo -e "\033[38;5;15m   0)\033[0m ← Back to main menu"
    echo

    case $warp_status in
        "not_installed")
            echo -e "\033[1;34m💡 Tip: Install WARP (1) to get started with Cloudflare's VPN\033[0m"
            ;;
        "installed")
            echo -e "\033[1;34m💡 Tip: Start WARP (2) to enable the VPN connection\033[0m"
            ;;
        "degraded")
            echo -e "\033[1;31m💡 Tip: WARP is up but not passing traffic — Restart (4), then Test (8)\033[0m"
            ;;
        "running")
            echo -e "\033[1;34m💡 Tip: Test connection (8) to verify WARP is working correctly\033[0m"
            ;;
    esac

    echo
    read -p "$(echo -e "\033[1;37mSelect option [0-9]:\033[0m ")" choice
}

# Примеры использования (страница 2)
show_usage_examples_page() {
    clear
    printf "\n${BLUE}═══════════════════════════════════════════════════════════════${NC}\n"
    printf "${BOLD}                      USAGE EXAMPLES                         ${NC}\n"
    printf "${BLUE}═══════════════════════════════════════════════════════════════${NC}\n\n"
    
    printf "${BOLD}${CYAN}WARP (via WireGuard interface):${NC}\n\n"
    
    printf "${BOLD}curl with WARP:${NC}\n"
    printf "${GREEN}curl --interface warp https://ifconfig.me${NC}\n\n"
    
    printf "${BOLD}wget with WARP:${NC}\n"
    printf "${GREEN}wget --bind-address=warp https://example.com${NC}\n\n"
    
    printf "${BOLD}Check WARP status:${NC}\n"
    printf "${GREEN}wg show warp${NC}\n"
    printf "${GREEN}curl --interface warp https://www.cloudflare.com/cdn-cgi/trace${NC}\n\n"
    
    printf "${DIM}Press Enter to continue...${NC}"
    read -r
}

# Команды тестирования (страница 3)
show_testing_commands_page() {
    clear
    printf "\n${BLUE}═══════════════════════════════════════════════════════════════${NC}\n"
    printf "${BOLD}                    TESTING COMMANDS                         ${NC}\n"
    printf "${BLUE}═══════════════════════════════════════════════════════════════${NC}\n\n"
    
    printf "${BOLD}${CYAN}Check Your IP:${NC}\n"
    printf "${GREEN}curl ifconfig.me${NC} ${DIM}# Direct connection${NC}\n"
    printf "${GREEN}curl --interface warp ifconfig.me${NC} ${DIM}# Through WARP${NC}\n"
    
    printf "${BOLD}${CYAN}Test WARP Interface:${NC}\n"
    printf "${GREEN}wg show warp${NC} ${DIM}# Check WireGuard interface${NC}\n"
    printf "${GREEN}ip link show warp${NC} ${DIM}# Check interface status${NC}\n\n"
    
    printf "${BOLD}${CYAN}Cloudflare WARP Test:${NC}\n"
    printf "${GREEN}curl --interface warp https://www.cloudflare.com/cdn-cgi/trace${NC}\n\n"
    
    printf "${BOLD}${CYAN}Speed Tests:${NC}\n"
    printf "${GREEN}curl --interface warp -o /dev/null -s -w \"%%{time_total}\\n\" https://speedtest.net${NC}\n"
    
    printf "${DIM}Press Enter to continue...${NC}"
    read -r
}

# Конфигурация XRay (страница 4)
show_xray_config_page() {
    clear
    printf "\n${BLUE}═══════════════════════════════════════════════════════════════${NC}\n"
    printf "${BOLD}                     XRAY CONFIGURATION                      ${NC}\n"
    printf "${BLUE}═══════════════════════════════════════════════════════════════${NC}\n\n"

    printf "${BOLD}${CYAN}Variant A — native Xray WireGuard outbound${NC}\n"
    printf "${DIM}Xray-core (>=1.6.5, current v26.x) dials WARP directly — no host${NC}\n"
    printf "${DIM}wg-quick interface needed. Works anywhere, incl. Docker (remnanode).${NC}\n\n"

    if [ -f "$WARP_XRAY_FILE" ]; then
        printf "${YELLOW}A ready-to-use outbound with YOUR WARP keys was generated at:${NC}\n"
        printf "${GREEN}  $WARP_XRAY_FILE${NC}\n\n"
        printf "${DIM}Current contents (paste as one of your Xray outbounds):${NC}\n"
        printf "${GREEN}"
        cat "$WARP_XRAY_FILE"
        printf "${NC}\n\n"
    else
        printf "${DIM}Template — fill secretKey/address from your wgcf profile${NC}\n"
        printf "${DIM}(install WARP via this script to auto-generate a filled version):${NC}\n"
        printf "${GREEN}"
        cat <<'EOF'
{
  "tag": "warp",
  "protocol": "wireguard",
  "settings": {
    "secretKey": "<wgcf PrivateKey>",
    "address": ["172.16.0.2/32", "2606:4700:110:8949:...:c8e1/128"],
    "peers": [
      {
        "publicKey": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
        "endpoint": "engage.cloudflareclient.com:2408",
        "allowedIPs": ["0.0.0.0/0", "::/0"]
      }
    ],
    "reserved": [0, 0, 0],
    "mtu": 1280,
    "noKernelTun": true
  }
}
EOF
        printf "${NC}\n\n"
    fi

    printf "${YELLOW}• \"noKernelTun\": true (default here) = userspace stack — works in${NC}\n"
    printf "${YELLOW}  Docker/LXC and on read-only /proc/sys. On a bare host with${NC}\n"
    printf "${YELLOW}  CAP_NET_ADMIN you may set it to false for faster kernel TUN.${NC}\n"
    printf "${YELLOW}• \"reserved\" is auto-computed from your WARP registration. If it${NC}\n"
    printf "${YELLOW}  shows [0, 0, 0], refresh it with:  $(basename "$0") regen-warp-xray${NC}\n\n"

    printf "${BOLD}${CYAN}Full example: WARP + routing${NC}\n\n"
    printf "${GREEN}"
    cat <<'EOF'
{
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" },
    {
      "tag": "warp",
      "protocol": "wireguard",
      "settings": {
        "secretKey": "<wgcf PrivateKey>",
        "address": ["172.16.0.2/32"],
        "peers": [
          {
            "publicKey": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
            "endpoint": "engage.cloudflareclient.com:2408"
          }
        ],
        "reserved": [0, 0, 0],
        "noKernelTun": true
      }
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "inboundTag": ["VTR-USA", "VTR-NL", "to-foreign-inbound"],
        "outboundTag": "warp",
        "domain": [
          "geosite:category-ads-all",
          "geosite:google",
          "geosite:cloudflare",
          "geosite:youtube",
          "geosite:netflix"
        ]
      },
      {
        "inboundTag": ["VTR-RU", "VTR-LOCAL", "local-inbound"],
        "outboundTag": "direct",
        "domain": ["geosite:private", "geosite:cn", "geosite:ru"]
      }
    ]
  }
}
EOF
    printf "${NC}\n\n"

    printf "${BOLD}${CYAN}Routing intent:${NC}\n"
    printf "${YELLOW}• Foreign inbounds + Ads/Streaming → WARP (native wireguard)${NC}\n"
    printf "${YELLOW}• Local inbounds + Private/RU/CN    → Direct${NC}\n\n"

    printf "${BOLD}${CYAN}Notes for the latest Xray-core (v26.x):${NC}\n"
    printf "${YELLOW}• Routing rules no longer need  \"type\": \"field\"  (removed/ignored).${NC}\n"
    printf "${YELLOW}• geosite:/geoip: tags need geosite.dat/geoip.dat in${NC}\n"
    printf "${YELLOW}  /usr/local/share/xray/  (or set XRAY_LOCATION_ASSET).${NC}\n"
    printf "${YELLOW}• A wireguard outbound can NOT carry streamSettings/sockopt;${NC}\n"
    printf "${YELLOW}  to chain it behind another proxy use dialerProxy on that proxy.${NC}\n\n"

    printf "${BOLD}${CYAN}Variant B — host interface (freedom + sockopt)${NC}\n"
    printf "${DIM}Binds Xray sockets to the wg-quick@warp kernel interface this script${NC}\n"
    printf "${DIM}installs. Fastest (kernel WireGuard), no keys inside the Xray config.${NC}\n\n"

    # The snippet is fully static (no per-account keys) — (re)generate on
    # demand instead of keeping a duplicate copy of the JSON here.
    if [ ! -f "$WARP_SOCKOPT_FILE" ]; then
        mkdir -p /etc/wireguard
        generate_warp_sockopt_outbound
    fi
    printf "${YELLOW}Ready-to-use outbound at:${NC} ${GREEN}$WARP_SOCKOPT_FILE${NC}\n\n"
    printf "${GREEN}"
    cat "$WARP_SOCKOPT_FILE"
    printf "${NC}\n\n"

    printf "${YELLOW}• Requires Xray to SEE the host 'warp' interface: bare-metal Xray${NC}\n"
    printf "${YELLOW}  or a container with network_mode: host (the node installed by${NC}\n"
    printf "${YELLOW}  remnanode.sh runs that way, so it fits). In a bridge-network${NC}\n"
    printf "${YELLOW}  container it will NOT work — use Variant A.${NC}\n"
    printf "${YELLOW}• Same tag \"warp\" as Variant A, so the routing examples above work${NC}\n"
    printf "${YELLOW}  unchanged. Paste only ONE variant into a config, never both.${NC}\n"
    printf "${YELLOW}• Depends on wg-quick@warp staying up — the watchdog installed by${NC}\n"
    printf "${YELLOW}  this script auto-restarts it (toggle: warp-manager watchdog-on/off).${NC}\n\n"

    printf "${BOLD}${CYAN}Which one to pick:${NC}\n"
    printf "${YELLOW}• Xray in a bridge-network container → Variant A (native wireguard)${NC}\n"
    printf "${YELLOW}• Xray on the bare host or in a network_mode: host container${NC}\n"
    printf "${YELLOW}  (such as remnanode)       → Variant B (faster, kernel WireGuard)${NC}\n\n"

    printf "${DIM}Press Enter to continue...${NC}"
    read -r
}

# Функция для тестирования соединений
test_connections() {
    clear
    echo -e "\033[1;37m🧪 Connection Testing\033[0m \033[38;5;244mv$SCRIPT_VERSION\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
    echo
    
    echo -e "\033[1;37m🌐 Testing direct connection...\033[0m"
    local direct_ip=$(curl -s --max-time 5 ifconfig.me 2>/dev/null || echo "Failed")
    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "Direct IP:" "$direct_ip"
    echo
    
    # Тест WARP
    echo -e "\033[1;37m📡 Testing WARP...\033[0m"
    local warp_status=$(check_warp_status)
    
    # A degraded WARP (interface up, probe failing) is exactly when the
    # diagnostics below are needed — the old "Service not running" hid them.
    if [ "$warp_status" = "running" ] || [ "$warp_status" = "degraded" ]; then
        if [ "$warp_status" = "degraded" ]; then
            printf "   \033[38;5;15m%-12s\033[0m \033[1;31m❌ Degraded — interface up, Cloudflare probe failing\033[0m\n" "Status:"
            wg show warp 2>/dev/null | grep -E "(endpoint|latest handshake|transfer)" | sed 's/^/   /' || true
        fi
        # Проверяем через WireGuard интерфейс
        if wg show warp >/dev/null 2>&1; then
            local warp_ip=$(curl -s --max-time 10 --interface warp https://ifconfig.me 2>/dev/null || echo "Failed")
            if [ "$warp_ip" != "Failed" ]; then
                printf "   \033[38;5;15m%-12s\033[0m \033[1;32m✅ %s\033[0m\n" "WARP IP:" "$warp_ip"
                if [ "$direct_ip" != "$warp_ip" ]; then
                    printf "   \033[38;5;15m%-12s\033[0m \033[1;32m✅ Working correctly\033[0m\n" "Status:"
                else
                    printf "   \033[38;5;15m%-12s\033[0m \033[1;33m⚠️  IP not changed\033[0m\n" "Status:"
                fi
            else
                printf "   \033[38;5;15m%-12s\033[0m \033[1;31m❌ Connection failed\033[0m\n" "WARP IP:"
            fi
        else
            printf "   \033[38;5;15m%-12s\033[0m \033[1;31m❌ Interface not found\033[0m\n" "WireGuard:"
        fi
        
        # Проверяем Cloudflare trace
        local trace_result=$(curl -s --max-time 10 --interface warp https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep "warp=" || echo "warp=off")
        local warp_enabled=$(echo "$trace_result" | cut -d'=' -f2)
        case "$warp_enabled" in
            on)
                printf "   \033[38;5;15m%-12s\033[0m \033[1;32m✅ Verified by Cloudflare\033[0m\n" "CF Trace:" ;;
            plus)
                printf "   \033[38;5;15m%-12s\033[0m \033[1;32m✅ Verified by Cloudflare (WARP+)\033[0m\n" "CF Trace:" ;;
            *)
                printf "   \033[38;5;15m%-12s\033[0m \033[1;33m⚠️  Not detected by CF\033[0m\n" "CF Trace:" ;;
        esac
    else
        printf "   \033[38;5;15m%-12s\033[0m \033[38;5;244m📦 Service not running\033[0m\n" "Status:"
    fi
    
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
    echo

    # Общая сводка
    echo -e "\033[1;37m📊 Summary:\033[0m"
    if [ "$warp_status" = "running" ] && wg show warp >/dev/null 2>&1; then
        echo -e "\033[1;32m✅ WARP is working correctly!\033[0m"
    elif [ "$warp_status" = "degraded" ]; then
        echo -e "\033[1;33m⚠️  WARP needs attention\033[0m"
    else
        echo -e "\033[1;31m❌ WARP is not working\033[0m"
    fi
    
    echo
    read -p "$(echo -e "\033[1;37mPress Enter to continue...\033[0m ")"
}

# Алиасы для совместимости с новой системой меню
install_warp_client() {
    print_banner
    auto_install_script_if_needed
    detect_os
    detect_arch
    update_packages
    install_warp
}

remove_warp_client() {
    print_banner
    confirm_action "Uninstall WARP? This deletes its config, account record and Xray snippets" || return 1
    uninstall_warp
}

# ===== XRAY EXAMPLES FUNCTION =====

show_xray_examples() {
    show_xray_config_page
}

# ===== WARP MEMORY DIAGNOSTIC FUNCTION =====

get_warp_memory_detailed() {
    echo -e "\033[1;37m🔍 WARP Memory Diagnostic:\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
    # 1. Проверка интерфейса
    if ip link show warp >/dev/null 2>&1; then
        echo -e "\033[1;32m✅ Interface warp exists\033[0m"
    else
        echo -e "\033[1;31m❌ Interface warp not found\033[0m"
        return 1
    fi
    
    # 2. Размер модуля WireGuard
    if [ -f "/proc/modules" ]; then
        local wg_info=$(grep "^wireguard" /proc/modules 2>/dev/null)
        if [ -n "$wg_info" ]; then
            echo -e "   ✅ Module loaded: $wg_info"
            local wg_size=$(echo "$wg_info" | awk '{print $2}')
            local wg_size_kb=$((wg_size / 1024))
            echo -e "   📊 Module size: ${wg_size} bytes (${wg_size_kb}KB)"
        else
            echo -e "   ❌ WireGuard module not found in /proc/modules"
        fi
    else
        echo -e "   ❌ /proc/modules not accessible"
    fi
    echo
    
    # 3. Проверка kernel workers
    echo -e "\033[1;36m⚙️ Kernel Workers:\033[0m"
    local workers=$(ps aux | grep -E "\[wg-crypt-warp\]|\[kworker.*wg-crypt-warp\]" | grep -v grep 2>/dev/null)
    if [ -n "$workers" ]; then
        local worker_count=$(echo "$workers" | wc -l)
        echo -e "   ✅ Found $worker_count WireGuard workers"
        echo "$workers" | sed 's/^/   /' | head -5
        if [ "$worker_count" -gt 5 ]; then
            echo -e "   \033[38;5;244m   ... and $((worker_count - 5)) more\033[0m"
        fi
    else
        echo -e "   ⚠️  No WireGuard workers found"
    fi
    echo
    
    # 4. Проверка активных соединений
    echo -e "\033[1;36m🔗 Active Connections:\033[0m"
    if command -v wg >/dev/null 2>&1; then
        local peer_info=$(wg show warp 2>/dev/null)
        if [ -n "$peer_info" ]; then
            echo -e "   ✅ WireGuard interface active"
            local peer_count=$(echo "$peer_info" | grep "peer:" | wc -l 2>/dev/null || echo 0)
            echo -e "   📊 Active peers: $peer_count"
            if [ "$peer_count" -gt 0 ]; then
                wg show warp | sed 's/^/   /'
            fi
        else
            echo -e "   ⚠️  No active WireGuard connections"
        fi
    else
        echo -e "   ❌ wg command not available"
    fi
    echo
    
    # 5. Проверка systemd сервиса
    echo -e "\033[1;36m🔧 Service Status:\033[0m"
    local service_status=$(systemctl is-active wg-quick@warp 2>/dev/null || echo "unknown")
    local service_memory=$(systemctl show wg-quick@warp --property=MemoryCurrent --value 2>/dev/null)
    
    echo -e "   Status: $service_status"
    echo -e "   Memory (systemd): $service_memory"
    
    local last_start=$(systemctl show wg-quick@warp --property=ActiveEnterTimestamp --value 2>/dev/null)
    if [ -n "$last_start" ] && [ "$last_start" != "n/a" ]; then
        echo -e "   Last start: $last_start"
    fi
    echo
    
    # Итоговая оценка памяти
    echo -e "\033[1;36m📊 Memory Estimation:\033[0m"
    local estimated_memory=$(get_service_memory "wg-quick@warp")
    echo -e "   💾 Estimated usage: \033[1;32m$estimated_memory\033[0m"
    echo
    
    echo -e "\033[1;33m💡 Note:\033[0m WireGuard operates in kernel space, making exact"
    echo -e "   memory measurement challenging. Values are estimated based on"
    echo -e "   module size, active workers, and connection state."
    echo
    
    read -p "Press Enter to continue..."
}

# ===== SCRIPT INSTALLATION FUNCTIONS =====

# Автоматическая установка скрипта в систему (если не установлен)
auto_install_script_if_needed() {
    # Проверяем, установлен ли скрипт уже
    if [ -f "/usr/local/bin/warp-manager" ]; then
        return 0  # Уже установлен
    fi
    
    # Проверяем, запущен ли скрипт локально (не из /usr/local/bin)
    local script_path="$(readlink -f "${BASH_SOURCE[0]}")"
    if [[ "$script_path" != "/usr/local/bin/warp-manager" ]]; then
        # Проверяем, что это не повторный вызов в той же сессии
        if [ "$AUTO_INSTALL_ATTEMPTED" = "true" ]; then
            return 0
        fi
        export AUTO_INSTALL_ATTEMPTED="true"
        
        echo
        info "Installing warp-manager script globally for easy access..."
        echo -e "\033[38;5;244m   This will allow you to use 'warp-manager' command from anywhere\033[0m"

        if install_warpmgr_best_available; then
            ok "✅ warp-manager script installed successfully at /usr/local/bin/warp-manager"
            echo -e "\033[1;37m💡 You can now use 'warp-manager' command from anywhere!\033[0m"
            echo
        else
            warn "Failed to install script globally, continuing with installation..."
        fi
    fi
}

install_warpmgr_script_globally() {
    info "Installing WARP Manager script globally..."
    if install_warpmgr_best_available; then
        ok "warp-manager script installed successfully at /usr/local/bin/warp-manager"
    else
        error_exit "Failed to install warp-manager script globally"
    fi
}

install_script_command() {
    check_root
    info "Installing warp-manager script globally"
    install_warpmgr_script_globally
    ok "✅ Script installed successfully!"
    echo -e "\033[1;37mYou can now run 'warp-manager' from anywhere\033[0m"
    echo
    echo -e "\033[1;37m📋 Quick commands to try:\033[0m"
    echo -e "   \033[38;5;15mwarp-manager version\033[0m       - Show version information"
    echo -e "   \033[38;5;15mwarp-manager status\033[0m        - Check WARP status"
    echo -e "   \033[38;5;15mwarp-manager install-warp\033[0m - Install WARP"
    echo -e "   \033[38;5;15mwarp-manager help\033[0m          - Show help information"
}

uninstall_script_command() {
    check_root
    if [ ! -f "/usr/local/bin/warp-manager" ]; then
        warn "warp-manager script is not installed globally"
        echo "Nothing to uninstall"
        exit 0
    fi
    
    read -p "Are you sure you want to remove the warp-manager script? (y/n): " -r
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Operation cancelled"
        exit 0
    fi
    
    info "Removing warp-manager script"
    rm -f /usr/local/bin/warp-manager
    ok "✅ Script removed successfully!"
}

# ===== MAIN FUNCTION =====

# Основная функция - обновленная версия
main() {
    check_root
    setup_colors
    
    # Если есть аргументы командной строки, выполняем их
    if [ -n "$COMMAND" ]; then
        case "$COMMAND" in
            install-warp)
                install_warp_client
                ;;
            install-warp-force|install-warp-f)
                FORCE_INSTALL=true install_warp_client
                ;;
            remove-warp)
                remove_warp_client
                ;;
            install-script)
                install_script_command
                ;;
            uninstall-script)
                uninstall_script_command
                ;;
            status)
                show_status
                ;;
            logs)
                # Supports: warp-manager logs, warp-manager logs warp
                if [ -n "$1" ]; then
                    show_logs "$1"
                else
                    show_logs warp
                fi
                ;;
            logs-warp)
                show_logs warp
                ;;
            test)
                test_connections
                ;;
            system-info)
                show_system_info
                ;;
            warp-memory)
                get_warp_memory_detailed
                ;;
            start-warp)
                control_service start warp
                ;;
            stop-warp)
                control_service stop warp
                ;;
            restart-warp)
                control_service restart warp
                ;;
            watchdog-on|warp-watchdog-on)
                if [ ! -f "$WARP_CONFIG_FILE" ]; then
                    error "WARP is not installed — run: $(basename "$0") install-warp"
                    exit 1
                fi
                install_warp_watchdog
                ;;
            watchdog-off|warp-watchdog-off)
                remove_warp_watchdog
                ;;
            regen-warp-xray|warp-reserved)
                regen_warp_xray_outbound
                ;;
            warp-plus|warp-license)
                apply_warp_plus "$1"
                ;;
            xray-examples)
                show_xray_examples
                ;;
            usage-examples)
                show_usage_examples
                ;;
            version|--version|-v)
                show_version
                ;;
            check-updates)
                check_for_updates
                ;;
            self-update|update)
                # Returns 1 when there is deliberately nothing to do (already
                # current, or refusing to downgrade) — not an error worth a trap.
                self_update || true
                ;;
            help|--help|-h)
                usage
                ;;
            *)
                error "Unknown command: $COMMAND"
                echo "Use '$0 help' for available commands"
                exit 1
                ;;
        esac
        return
    fi
    
    # Интерактивный режим - автоматическая установка скрипта если нужно
    auto_install_script_if_needed
    
    # Интерактивный режим - проверяем обновления при первом запуске
    if check_for_updates 2>/dev/null; then
        echo
    fi
    
    # Интерактивный режим - основной цикл меню
    while true; do
        show_main_menu
        
        case "$choice" in
            1)
                # WARP Menu
                while true; do
                    show_warp_menu
                    case "$choice" in
                        1) install_warp_client; read -p "Press Enter to continue..." ;;
                        2) control_service start warp; read -p "Press Enter to continue..." ;;
                        3) control_service stop warp; read -p "Press Enter to continue..." ;;
                        4) control_service restart warp; read -p "Press Enter to continue..." ;;
                        5) remove_warp_client; read -p "Press Enter to continue..." ;;
                        6) show_status; read -p "Press Enter to continue..." ;;
                        7) show_logs warp ;;
                        8) test_connections ;;
                        9)
                            read -p "$(echo -e "\033[1;37mEnter WARP+ license key:\033[0m ")" warp_plus_key
                            if [ -n "$warp_plus_key" ]; then
                                apply_warp_plus "$warp_plus_key"
                            else
                                warn "No key entered — cancelled"
                            fi
                            read -p "Press Enter to continue..."
                            ;;
                        0) break ;;
                        *) echo -e "\033[1;31mInvalid option. Press Enter to try again...\033[0m"; read ;;
                    esac
                done
                ;;
            2)
                # Test Connections
                test_connections
                ;;
            3)
                # View Logs
                show_logs warp
                ;;
            4)
                # System Information
                show_system_info
                ;;
            5)
                # XRay Configuration
                show_xray_config_page
                ;;
            6)
                # Help & Usage Examples
                clear
                echo -e "\033[1;37m❓ Help & Usage\033[0m"
                echo "1) General Help"
                echo "2) Usage Examples"
                echo "3) Testing Commands"
                echo "0) Back"
                read -p "Select option: " help_choice
                case "$help_choice" in
                    1) show_help ;;
                    2) show_usage_examples_page ;;
                    3) show_testing_commands_page ;;
                esac
                ;;
            7)
                # Check Updates
                clear
                echo -e "\033[1;37m🔄 Update Manager\033[0m"
                echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
                echo
                show_version
                echo
                if check_for_updates; then
                    echo
                    read -p "Do you want to update now? (y/n): " update_choice
                    if [[ "$update_choice" =~ ^[Yy]$ ]]; then
                        self_update
                    fi
                fi
                echo
                read -p "Press Enter to continue..."
                ;;
            0)
                echo -e "\033[1;32m👋 Goodbye!\033[0m"
                exit 0
                ;;
            *)
                echo -e "\033[1;31mInvalid option. Press Enter to try again...\033[0m"
                read -r
                ;;
        esac
    done
}

# Run main function
main "$@"
