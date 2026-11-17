#!/usr/bin/env bash
# Abiotic Factor dedicated server launcher.
#
#   validate env -> check /data writable -> update game files
#   -> create Wine prefix -> exec the server
#
# Runs as the unprivileged image user (UID 10000). It never tries to fix
# permissions itself; it explains what to run on the host instead.
#
# Usage: launcher.sh [run|healthcheck|mask]   (default: run)

set -euo pipefail
shopt -s nullglob

readonly APP_ID=2857200
readonly DATA_DIR=/data
readonly SERVER_DIR="${DATA_DIR}/server"
readonly EXE_REL="AbioticFactor/Binaries/Win64/AbioticFactorServer-Win64-Shipping.exe"
readonly LOG_DIR="${SERVER_DIR}/AbioticFactor/Saved/Logs"
readonly LOG_FILE="${LOG_DIR}/AbioticFactor.log"
readonly STATE_FILE=/tmp/af-launcher.state
readonly MIN_FREE_GB=8

log()  { printf '[launcher] %s\n' "$*"; }
warn() { printf '[launcher] WARNING: %s\n' "$*" >&2; }
die()  { printf '[launcher] ERROR: %s\n' "$1" >&2; exit "${2:-1}"; }
state() { printf '%s\n' "$1" > "$STATE_FILE" 2>/dev/null || true; }

###############################################################################
# Public configuration (the AF_* API). Every variable is documented in
# README.md; defaults here must match the README and nix/module.nix.
###############################################################################
AF_SERVER_NAME="${AF_SERVER_NAME:-Abiotic Factor Server}"
AF_SERVER_PASSWORD="${AF_SERVER_PASSWORD:-}"
AF_ADMIN_PASSWORD="${AF_ADMIN_PASSWORD:-}"
AF_MAX_PLAYERS="${AF_MAX_PLAYERS:-6}"
AF_GAME_PORT="${AF_GAME_PORT:-7777}"
AF_QUERY_PORT="${AF_QUERY_PORT:-27015}"
AF_WORLD_SAVE_NAME="${AF_WORLD_SAVE_NAME:-Cascade}"
AF_AUTO_UPDATE="${AF_AUTO_UPDATE:-true}"
AF_VALIDATE_FILES="${AF_VALIDATE_FILES:-false}"
AF_EXTRA_ARGS="${AF_EXTRA_ARGS:-}"
AF_DRY_RUN="${AF_DRY_RUN:-false}"

###############################################################################
# Healthcheck (invoked by Docker/Podman HEALTHCHECK, separate process).
###############################################################################
healthcheck() {
    local st
    st="$(cat "$STATE_FILE" 2>/dev/null || echo unknown)"
    case "$st" in
        validating|updating|prefix)
            # Long first-start download: healthy while the launcher works.
            exit 0 ;;
        server) ;;
        *) echo "launcher state: ${st}"; exit 1 ;;
    esac
    # A2S_INFO request. Any reply (info or challenge) proves the server's
    # Steam query socket is up. Bash's read -t gives us a timeout.
    local reply=""
    exec 3<>"/dev/udp/127.0.0.1/${AF_QUERY_PORT}" || exit 1
    printf '\xff\xff\xff\xffTSource Engine Query\x00' >&3
    LC_ALL=C IFS= read -r -t 5 -N 1 reply <&3 || true
    exec 3>&-
    if [[ -n "$reply" ]]; then exit 0; fi
    echo "no A2S reply on 127.0.0.1:${AF_QUERY_PORT}/udp"
    exit 1
}

###############################################################################
# Validation
###############################################################################
errors=()
err() { errors+=("$1"); }

is_bool() { [[ "$1" == true || "$1" == false ]]; }
is_int_in() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= $2 && 10#$1 <= $3 )); }

validate_env() {
    is_int_in "$AF_MAX_PLAYERS" 1 24 \
        || err "AF_MAX_PLAYERS='${AF_MAX_PLAYERS}' must be an integer from 1 to 24 (the server's limit; more than 6 is not recommended)."
    is_int_in "$AF_GAME_PORT" 1024 65535 \
        || err "AF_GAME_PORT='${AF_GAME_PORT}' must be an integer from 1024 to 65535."
    is_int_in "$AF_QUERY_PORT" 1024 65535 \
        || err "AF_QUERY_PORT='${AF_QUERY_PORT}' must be an integer from 1024 to 65535."
    if [[ "$AF_GAME_PORT" == "$AF_QUERY_PORT" ]]; then
        err "AF_GAME_PORT and AF_QUERY_PORT must differ (both are ${AF_GAME_PORT})."
    fi
    local b
    for b in AF_AUTO_UPDATE AF_VALIDATE_FILES AF_DRY_RUN; do
        is_bool "${!b}" || err "${b}='${!b}' must be 'true' or 'false'."
    done
    if [[ -z "$AF_SERVER_NAME" ]]; then
        err "AF_SERVER_NAME must not be empty."
    elif [[ "$AF_SERVER_NAME" == *'"'* || "$AF_SERVER_NAME" =~ [[:cntrl:]] ]]; then
        err "AF_SERVER_NAME must not contain double quotes or control characters."
    elif (( ${#AF_SERVER_NAME} > 63 )); then
        err "AF_SERVER_NAME is ${#AF_SERVER_NAME} characters; Steam allows at most 63."
    fi
    [[ "$AF_WORLD_SAVE_NAME" =~ ^[A-Za-z0-9_-]{1,64}$ ]] \
        || err "AF_WORLD_SAVE_NAME='${AF_WORLD_SAVE_NAME}' may only contain letters, digits, '_' and '-' (it is a folder name)."
    # Passwords are passed as -Key=value; the server cannot parse spaces or
    # quotes there. Never print the value itself.
    local p
    for p in AF_SERVER_PASSWORD AF_ADMIN_PASSWORD; do
        if [[ "${!p}" =~ [[:space:]\"\'] || "${!p}" =~ [[:cntrl:]] ]]; then
            err "${p} must not contain spaces, quotes or control characters (value not shown)."
        fi
    done

    if (( ${#errors[@]} > 0 )); then
        printf '[launcher] ERROR: invalid configuration:\n' >&2
        printf '  - %s\n' "${errors[@]}" >&2
        printf '[launcher] See README.md, "Configuration", for every AF_* variable.\n' >&2
        exit 2
    fi
}

###############################################################################
# /data must be writable. Never chown: explain the host-side fix instead.
###############################################################################
check_data_dir() {
    local uid gid owner probe
    uid="$(id -u)"; gid="$(id -g)"
    owner="$(stat -c '%u:%g' "$DATA_DIR" 2>/dev/null || echo unknown)"
    probe="${DATA_DIR}/.write-test.$$"
    if [[ -d "$DATA_DIR" ]] && ( : > "$probe" ) 2>/dev/null; then
        rm -f "$probe"
        return 0
    fi
    cat >&2 <<EOF
[launcher] ERROR: ${DATA_DIR} is not writable by this container (running as UID ${uid}, GID ${gid}).
           ${DATA_DIR} is owned by ${owner} as seen inside the container.

  The container never changes ownership itself. Fix it on the host, then restart:

  * Named volume (recommended, works out of the box):
        docker run ... -v abiotic-data:/data ...

  * Docker (rootful) with a bind mount, e.g. -v /srv/abiotic:/data:
        sudo chown -R 10000:10000 /srv/abiotic

  * Rootless Podman with a bind mount:
        podman unshare chown -R 10000:10000 /srv/abiotic
    or keep the directory owned by your own user and map it in:
        podman run --userns=keep-id:uid=10000,gid=10000 ...

  * Rootless Docker (or no sudo at hand), with a bind mount:
        docker run --rm --user 0 -v /srv/abiotic:/data debian:stable-slim chown -R 10000:10000 /data

  * NixOS module: services.abiotic-factor.dataDir is created 10000:10000
    by systemd-tmpfiles; check it was not changed by hand.

  * --read-only without a volume: ${DATA_DIR} must be a volume or bind mount.
EOF
    exit 3
}

check_free_space() {
    local avail_kb
    avail_kb="$(df -Pk "$DATA_DIR" 2>/dev/null | awk 'NR==2 {print $4}')" || return 0
    [[ "$avail_kb" =~ ^[0-9]+$ ]] || return 0
    if (( avail_kb < MIN_FREE_GB * 1024 * 1024 )); then
        warn "only $(( avail_kb / 1024 / 1024 )) GB free in ${DATA_DIR}; the server needs about ${MIN_FREE_GB} GB including updates."
    fi
}

###############################################################################
# Game files
###############################################################################
update_game() {
    if [[ "$AF_AUTO_UPDATE" != true ]]; then
        log "AF_AUTO_UPDATE=false: skipping update."
        [[ -f "${SERVER_DIR}/${EXE_REL}" ]] \
            || die "AF_AUTO_UPDATE=false but no server found at ${SERVER_DIR}/${EXE_REL}. Start once with AF_AUTO_UPDATE=true to download it." 4
        return 0
    fi
    state updating
    local args=(-app "$APP_ID" -os windows -osarch 64 -dir "$SERVER_DIR")
    [[ "$AF_VALIDATE_FILES" == true ]] && args+=(-validate)
    log "Updating server files from Steam (app ${APP_ID}, anonymous, DepotDownloader ${DEPOTDOWNLOADER_VERSION:-?})."
    [[ -f "${SERVER_DIR}/${EXE_REL}" ]] || log "First start: downloading about 3.5 GB (plus ~0.8 GB Wine prefix). This can take a while."
    mkdir -p "$SERVER_DIR"
    ( cd "$DATA_DIR" && DepotDownloader "${args[@]}" ) \
        || die "DepotDownloader failed (see output above). Check network access to Steam and free space in ${DATA_DIR}." 5
    [[ -f "${SERVER_DIR}/${EXE_REL}" ]] \
        || die "download finished but ${EXE_REL} is missing." 5
}

###############################################################################
# Wine prefix
###############################################################################
ensure_prefix() {
    if [[ -f "${WINEPREFIX}/system.reg" ]]; then
        return 0
    fi
    state prefix
    log "Creating Wine prefix in ${WINEPREFIX} (one-time)."
    mkdir -p "$WINEPREFIX"
    # No display: DISPLAY is unset, so Wine never opens a window.
    unset DISPLAY
    wineboot --init >/dev/null 2>&1 || die "wineboot failed to create the prefix in ${WINEPREFIX}." 6
    wineserver --wait 2>/dev/null || true
    [[ -f "${WINEPREFIX}/system.reg" ]] || die "Wine prefix was not created in ${WINEPREFIX}." 6
}

###############################################################################
# Log forwarding and secret masking.
#
# The server writes its full log to Saved/Logs/AbioticFactor.log and, under
# Wine, a shorter copy of it to stdout. We follow the file by name (the
# server rotates it on every start) and discard the server's stdout, so
# `docker logs` shows the complete log exactly once. stderr (Wine and crash
# output) is kept.
#
# The server logs its own command line ("LogInit: Command Line: ...
# -ServerPassword=..."), so everything we forward goes through mask().
# Literal replacement, longest secret first. The log FILE on
# disk still contains the passwords; that is the game's doing.
###############################################################################
mask() {
    # Pure bash on purpose: secrets never appear in any process's argv
    # (visible to every host user via ps), and there is no awk input
    # buffering. Quoted patterns are literal, not globs.
    local line a="$AF_SERVER_PASSWORD" b="$AF_ADMIN_PASSWORD"
    if (( ${#b} > ${#a} )); then local t="$a"; a="$b"; b="$t"; fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$a" ]] && line="${line//"$a"/********}"
        [[ -n "$b" ]] && line="${line//"$b"/********}"
        printf '%s\n' "$line"
    done
}

forward_log() {
    mkdir -p "$LOG_DIR"
    tail -n 0 -F "$LOG_FILE" 2>/dev/null | mask &
}

###############################################################################
# Main
###############################################################################
run() {
    state validating
    validate_env
    check_data_dir
    check_free_space
    update_game
    ensure_prefix

    # Command-line flags, verified against the official documentation:
    #   https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Technical-%E2%80%90-Launch-Parameters
    #   https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Guide-%E2%80%90-Quickstart
    # (wiki revision c99aecc, 2026-10-27).
    # -log/-newconsole are omitted: they only open a console window (and do
    # not make Ctrl-C/SIGINT graceful under Wine; see docs/HARDENING.md).
    # -tcp (from community Linux guides, not in the official docs) is not
    # needed: tested, the server registers with Steam and EOS without it.
    # -NoAsyncLoadingThread is omitted: the Launch Parameters page says it is
    # "not currently recommended after server community feedback".
    local cmd=(
        wine "${SERVER_DIR}/${EXE_REL}"
        -useperfthreads
        "-PORT=${AF_GAME_PORT}"
        "-QueryPort=${AF_QUERY_PORT}"
        "-MaxServerPlayers=${AF_MAX_PLAYERS}"
        "-SteamServerName=${AF_SERVER_NAME}"
        "-WorldSaveName=${AF_WORLD_SAVE_NAME}"
    )
    local shown=("${cmd[@]}")
    if [[ -n "$AF_SERVER_PASSWORD" ]]; then
        cmd+=("-ServerPassword=${AF_SERVER_PASSWORD}"); shown+=("-ServerPassword=********")
    fi
    if [[ -n "$AF_ADMIN_PASSWORD" ]]; then
        cmd+=("-AdminPassword=${AF_ADMIN_PASSWORD}"); shown+=("-AdminPassword=********")
    fi
    if [[ -n "$AF_EXTRA_ARGS" ]]; then
        # Whitespace-separated, no globbing, no quote processing.
        local extra
        set -f
        read -r -a extra <<< "$AF_EXTRA_ARGS"
        set +f
        cmd+=("${extra[@]}"); shown+=("${extra[@]}")
    fi

    log "Starting: ${shown[*]}"
    if [[ "$AF_DRY_RUN" == true ]]; then
        log "AF_DRY_RUN=true: not starting the server."
        exit 0
    fi

    forward_log
    state server
    cd "${SERVER_DIR}/AbioticFactor/Binaries/Win64"
    # exec keeps the server as tini's direct child (signals, exit code).
    exec "${cmd[@]}" >/dev/null 2> >(mask >&2)
}

case "${1:-run}" in
    run) run ;;
    healthcheck) healthcheck ;;
    mask) mask ;;   # stdin -> stdout with passwords masked (used by tests)
    *) die "unknown command '$1' (expected: run, healthcheck, mask)" 64 ;;
esac
