#!/usr/bin/env bash
# Abiotic Factor dedicated server launcher.
#
#   validate env -> check /data writable -> update game files
#   -> create Wine prefix -> install sandbox ini -> back up the world if
#   the mod list changed -> exec the server
#
# Runs as the unprivileged image user (UID 10000). It never tries to fix
# permissions itself; it explains what to run on the host instead.
#
# Usage: launcher.sh [run|healthcheck|mask|watch]   (default: run)

set -euo pipefail
shopt -s nullglob

readonly APP_ID=2857200
readonly DATA_DIR=/data
readonly SERVER_DIR="${DATA_DIR}/server"
readonly EXE_REL="AbioticFactor/Binaries/Win64/AbioticFactorServer-Win64-Shipping.exe"
readonly LOG_DIR="${SERVER_DIR}/AbioticFactor/Saved/Logs"
readonly LOG_FILE="${LOG_DIR}/AbioticFactor.log"
readonly SAVED_DIR="${SERVER_DIR}/AbioticFactor/Saved"
# -SandboxIniPath is relative to Saved/ (official Launch Parameters page).
readonly SANDBOX_REL="Config/Managed/SandboxSettings.ini"
readonly SANDBOX_MAX_BYTES=65536
readonly STATE_FILE=/tmp/af-launcher.state
readonly MIN_FREE_GB=8
# mod.io: -ModsDir must be on Wine's C: drive (inside the prefix in /data).
# Tested (Wine 10.0, game 1.5): with -ModioToken, any Z: path (the Linux
# filesystem), including the default Saved\mod.io, fails with "Could not
# create folder" (Windows error 4390), and the server refuses to start.
readonly MODS_DIR_WIN='C:\modio'
readonly MODS_STATE_DIR="${DATA_DIR}/.af-mods"
readonly MODS_BACKUP_DIR="${DATA_DIR}/backups/mod-changes"
readonly MODS_BACKUP_KEEP=5
readonly MOD_INSTALL_TIMEOUT_DEFAULT=900
# Exact server log lines (tested, game 1.5).
readonly LOG_MODS_READY='Server mods ready'
readonly LOG_MODS_FAILED='the server cannot start'
readonly LOG_SESSION_READY='Session creation completed'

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
AF_SANDBOX_INI="${AF_SANDBOX_INI:-}"
AF_MODS="${AF_MODS:-}"
AF_MODIO_TOKEN="${AF_MODIO_TOKEN:-}"
AF_MOD_INSTALL_TIMEOUT="${AF_MOD_INSTALL_TIMEOUT:-}"
AF_MODS_OVERRIDE_WARNINGS="${AF_MODS_OVERRIDE_WARNINGS:-false}"
AF_MODS_BACKUP="${AF_MODS_BACKUP:-true}"
AF_DRY_RUN="${AF_DRY_RUN:-false}"

# AF_MODS normalized by parse_mods: IDs in the given order, no duplicates.
mods=()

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
        mods)
            # The server downloads its mods before it opens the query port.
            # Healthy while that can still take, then query it like a
            # running server (the log watcher may have missed the line).
            local limit age
            limit="${AF_MOD_INSTALL_TIMEOUT:-$MOD_INSTALL_TIMEOUT_DEFAULT}"
            [[ "$limit" =~ ^[0-9]+$ ]] || limit="$MOD_INSTALL_TIMEOUT_DEFAULT"
            age=$(( $(date +%s) - $(stat -c %Y "$STATE_FILE" 2>/dev/null || echo 0) ))
            if (( age < 10#$limit + 300 )); then exit 0; fi ;;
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
    for b in AF_AUTO_UPDATE AF_VALIDATE_FILES AF_DRY_RUN AF_MODS_OVERRIDE_WARNINGS AF_MODS_BACKUP; do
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

    validate_sandbox_ini
    validate_mods

    if (( ${#errors[@]} > 0 )); then
        printf '[launcher] ERROR: invalid configuration:\n' >&2
        printf '  - %s\n' "${errors[@]}" >&2
        printf '[launcher] See README.md, "Configuration", for every AF_* variable.\n' >&2
        exit 2
    fi
}

###############################################################################
# Managed sandbox settings (AF_SANDBOX_INI).
#
# Empty: the server uses the per-world file in
# Saved/SaveGames/Server/Worlds/<world>/SandboxSettings.ini, as before.
# Set: the file (normally a read-only mount at /config/SandboxSettings.ini)
# is checked, copied to Saved/${SANDBOX_REL} on every start and passed with
# -SandboxIniPath. The copy is what the server reads (and may write); the
# source always wins on the next start.
###############################################################################
validate_sandbox_ini() {
    [[ -n "$AF_SANDBOX_INI" ]] || return 0
    # Unreal parses launch parameters case-insensitively.
    if [[ "${AF_EXTRA_ARGS,,}" == *-sandboxinipath=* ]]; then
        err "AF_EXTRA_ARGS contains -SandboxIniPath= while AF_SANDBOX_INI is set; use only AF_SANDBOX_INI."
    fi
    local f="$AF_SANDBOX_INI"
    if [[ "$f" != /* ]]; then
        err "AF_SANDBOX_INI='${f}' must be an absolute path inside the container (e.g. /config/SandboxSettings.ini)."
        return 0
    fi
    if [[ -d "$f" ]]; then
        err "AF_SANDBOX_INI='${f}' is a directory, not a file. Docker creates a directory when the host file of a bind mount does not exist: stop the container, delete that directory on the host, create the file (cp SandboxSettings.ini.example SandboxSettings.ini) and start again."
        return 0
    fi
    if [[ ! -e "$f" ]]; then
        err "AF_SANDBOX_INI='${f}' does not exist. Mount the file there (compose.yaml: uncomment the SandboxSettings.ini volume) or unset AF_SANDBOX_INI."
        return 0
    fi
    if [[ ! -f "$f" || ! -r "$f" ]]; then
        err "AF_SANDBOX_INI='${f}' is not a readable regular file for UID $(id -u) (on the host: chmod 0644 it, or chown it to 10000)."
        return 0
    fi
    local size
    size="$(stat -c %s "$f")"
    if (( size == 0 )); then
        err "AF_SANDBOX_INI='${f}' is empty."
        return 0
    elif (( size > SANDBOX_MAX_BYTES )); then
        err "AF_SANDBOX_INI='${f}' is ${size} bytes; a sandbox settings file is a few KB (limit ${SANDBOX_MAX_BYTES})."
        return 0
    fi
    # Format: [SandboxSettings] first, then Key=Value lines. ';' and '#'
    # comments and blank lines are allowed; CRLF line endings too.
    local line n=0 header=0 keys=0 bad=()
    local re_skip='^[[:space:]]*([;#].*)?$' re_section='^\[.*\]$' re_kv='^[A-Za-z][A-Za-z0-9_]*=[^[:cntrl:]]*$'
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ $re_skip ]] && continue
        if [[ "$line" == "[SandboxSettings]" ]]; then
            if (( header )); then bad+=("line ${n}: duplicate [SandboxSettings] header"); fi
            header=1
        elif [[ "$line" =~ $re_section ]]; then
            bad+=("line ${n}: unexpected section ${line} (only [SandboxSettings] is used)")
        elif [[ "$line" =~ $re_kv ]]; then
            if (( ! header )); then bad+=("line ${n}: key before the [SandboxSettings] header"); fi
            keys=$((keys + 1))
        else
            bad+=("line ${n}: not Key=Value")
        fi
    done < "$f"
    (( header )) || bad+=("no [SandboxSettings] header")
    (( keys )) || bad+=("no settings")
    if (( ${#bad[@]} > 0 )); then
        local msg
        msg="$(printf '%s; ' "${bad[@]:0:5}")"
        (( ${#bad[@]} > 5 )) && msg+="... and $(( ${#bad[@]} - 5 )) more; "
        err "AF_SANDBOX_INI='${f}' is not a valid SandboxSettings.ini: ${msg%; }."
    fi
}

install_sandbox_ini() {
    [[ -n "$AF_SANDBOX_INI" ]] || return 0
    local dst="${SAVED_DIR}/${SANDBOX_REL}" tmp
    mkdir -p "${dst%/*}"
    tmp="${dst}.tmp.$$"
    if ! { cp -- "$AF_SANDBOX_INI" "$tmp" && chmod 0644 "$tmp" && mv -f -- "$tmp" "$dst"; }; then
        rm -f -- "$tmp"
        die "could not copy ${AF_SANDBOX_INI} to ${dst}." 7
    fi
    log "Sandbox settings: ${AF_SANDBOX_INI} -> Saved/${SANDBOX_REL} (sha256 $(sha256sum < "$dst" | cut -c1-12)). In-game sandbox changes are replaced on every start."
}

###############################################################################
# mod.io mods (AF_MODS, AF_MODIO_TOKEN, ...).
#
# The server downloads the listed mods from mod.io on every start (tested:
# even with a token it fetches them again, so each start gets the newest
# version). With a token it also adds the mods they depend on. Clients are
# offered the server's mods when they join.
###############################################################################
parse_mods() {
    mods=()
    local raw id seen=" " bad=()
    # IDs separated by ';', ',' or whitespace. No globbing.
    set -f
    read -r -a raw <<< "${AF_MODS//[;,]/ }"
    set +f
    for id in "${raw[@]}"; do
        if [[ ! "$id" =~ ^[0-9]{1,12}$ ]]; then
            bad+=("$id")
        elif [[ "$seen" != *" $((10#$id)) "* ]]; then
            mods+=("$((10#$id))")
            seen+="$((10#$id)) "
        fi
    done
    if (( ${#bad[@]} > 0 )); then
        err "AF_MODS: '${bad[*]:0:5}' is not a mod.io mod ID. Use the numeric ID from the mod's page on mod.io (e.g. AF_MODS=6472275;6472552), not its name."
    fi
}

validate_mods() {
    parse_mods
    local extra="${AF_EXTRA_ARGS,,}" f
    # A token in AF_EXTRA_ARGS would be logged unmasked: never allow it.
    if [[ "$extra" == *-modiotoken=* ]]; then
        err "AF_EXTRA_ARGS contains -ModioToken=; use AF_MODIO_TOKEN instead (it is masked in the logs, AF_EXTRA_ARGS is not)."
    fi
    if (( ${#mods[@]} > 0 )); then
        for f in -mods= -modsdir= -modinstalltimeout= -overridemodwarnings; do
            if [[ "$extra" == *"$f"* ]]; then
                err "AF_EXTRA_ARGS contains ${f%=} while AF_MODS is set; use only the AF_MODS* variables."
            fi
        done
    fi
    if [[ -n "$AF_MODIO_TOKEN" ]]; then
        # mod.io tokens are JWTs. Never print the value.
        if [[ ! "$AF_MODIO_TOKEN" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
            err "AF_MODIO_TOKEN must not contain spaces, quotes or control characters (value not shown). Paste the token from https://mod.io/me/access exactly."
        elif (( ${#AF_MODIO_TOKEN} > 8192 )); then
            err "AF_MODIO_TOKEN is ${#AF_MODIO_TOKEN} characters; a mod.io token is a few KB at most (value not shown)."
        fi
    fi
    if [[ -n "$AF_MOD_INSTALL_TIMEOUT" ]]; then
        is_int_in "$AF_MOD_INSTALL_TIMEOUT" 60 7200 \
            || err "AF_MOD_INSTALL_TIMEOUT='${AF_MOD_INSTALL_TIMEOUT}' must be a number of seconds from 60 to 7200 (empty: the server's default, ${MOD_INSTALL_TIMEOUT_DEFAULT})."
    fi
}

warn_mods() {
    if (( ${#mods[@]} == 0 )); then
        [[ -z "$AF_MODIO_TOKEN" ]] || warn "AF_MODIO_TOKEN is set but AF_MODS is empty: no mods are loaded."
        return 0
    fi
    log "Mods: ${#mods[@]} listed ($(IFS=';'; echo "${mods[*]}")); the server downloads them from mod.io on every start."
    if [[ -z "$AF_MODIO_TOKEN" ]]; then
        warn "AF_MODIO_TOKEN is not set: mods that your mods depend on are NOT downloaded; list them in AF_MODS yourself, or set a mod.io token (README, \"Mods\")."
    fi
}

# Copy the world before the first start with a different mod list: removing
# a mod deletes its content from the world, and adding one writes into it.
# The last applied list is kept per world in ${MODS_STATE_DIR}.
backup_on_mod_change() {
    local world="$AF_WORLD_SAVE_NAME"
    local list_file="${MODS_STATE_DIR}/${world}.list"
    local world_dir="${SAVED_DIR}/SaveGames/Server/Worlds/${world}"
    local now prev=""
    # Sorted: only the set of mods matters, not the order.
    now=""
    if (( ${#mods[@]} > 0 )); then
        now="$(printf '%s\n' "${mods[@]}" | sort -n | paste -sd';' -)"
    fi
    if [[ -f "$list_file" ]]; then prev="$(cat "$list_file")"; fi
    [[ "$now" == "$prev" ]] && return 0

    if [[ "$AF_MODS_BACKUP" == true && -d "$world_dir" ]]; then
        local ts dst tmp
        # Nanoseconds: two changes within a second must not share a name.
        ts="$(date -u +%Y%m%dT%H%M%S.%NZ)"
        dst="${MODS_BACKUP_DIR}/${world}/${ts}"
        tmp="${dst}.tmp.$$"
        log "Mod list changed for world '${world}' (before: ${prev:-none}; now: ${now:-none}). Backing up the world to ${dst}."
        if ! { mkdir -p "$tmp" && cp -a -- "$world_dir" "$tmp/${world}" \
               && printf 'world=%s\nmods_before=%s\nmods_after=%s\n' "$world" "$prev" "$now" > "$tmp/MODS.txt" \
               && mv -- "$tmp" "$dst"; }; then
            rm -rf -- "$tmp"
            die "could not back up ${world_dir} to ${dst} (disk full?). Free space, or set AF_MODS_BACKUP=false to start without a backup." 8
        fi
        # Keep the newest ${MODS_BACKUP_KEEP}; names sort by time.
        local old=("${MODS_BACKUP_DIR}/${world}"/[0-9]*Z)
        local n=$(( ${#old[@]} - MODS_BACKUP_KEEP )) i
        for (( i = 0; i < n; i++ )); do
            rm -rf -- "${old[i]}" && log "Removed old mod-change backup ${old[i]##*/}."
        done
    elif [[ "$AF_MODS_BACKUP" != true && -d "$world_dir" ]]; then
        warn "Mod list changed for world '${world}' and AF_MODS_BACKUP=false: no backup taken."
    fi
    mkdir -p "$MODS_STATE_DIR"
    if ! { printf '%s\n' "$now" > "${list_file}.tmp.$$" && mv -f -- "${list_file}.tmp.$$" "$list_file"; }; then
        die "could not write ${list_file}." 8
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
    local line s i j t secrets=()
    for s in "$AF_SERVER_PASSWORD" "$AF_ADMIN_PASSWORD" "$AF_MODIO_TOKEN"; do
        if [[ -n "$s" ]]; then secrets+=("$s"); fi
    done
    # Longest first, so a secret that contains another is masked whole.
    for (( i = 1; i < ${#secrets[@]}; i++ )); do
        for (( j = i; j > 0 && ${#secrets[j]} > ${#secrets[j-1]}; j-- )); do
            t="${secrets[j]}"; secrets[j]="${secrets[j-1]}"; secrets[j-1]="$t"
        done
    done
    while IFS= read -r line || [[ -n "$line" ]]; do
        for s in "${secrets[@]}"; do line="${line//"$s"/********}"; done
        printf '%s\n' "$line"
    done
}

# Reads the (already masked) server log, passes it through and acts on the
# mod lines: "mods ready" moves the healthcheck from `mods` to `server`; a
# refused mod set stops the server at once instead of the game's own
# 5-minute wait. $1 is the server's PID (empty in tests: exit 8 instead).
watch_log() {
    local pid="${1:-}" line
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '%s\n' "$line"
        case "$line" in
            *"$LOG_MODS_READY"*|*"$LOG_SESSION_READY"*)
                if [[ "$(cat "$STATE_FILE" 2>/dev/null)" == mods ]]; then state server; fi ;;
            *"$LOG_MODS_FAILED"*)
                state modsfailed
                printf '[launcher] ERROR: the server refused to start because a mod could not be installed or loaded (see the errors above). Check the IDs in AF_MODS and AF_MODIO_TOKEN, wait for the mod to be updated for this game version, or set AF_MODS_OVERRIDE_WARNINGS=true to start with the mods that did load.\n' >&2
                if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; else exit 8; fi ;;
        esac
    done
}

forward_log() {
    mkdir -p "$LOG_DIR"
    # $$ is the launcher's PID, which `exec` hands to the server.
    tail -n 0 -F "$LOG_FILE" 2>/dev/null | mask | watch_log "$$" &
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
    install_sandbox_ini
    warn_mods
    backup_on_mod_change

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
    if [[ -n "$AF_SANDBOX_INI" ]]; then
        cmd+=("-SandboxIniPath=${SANDBOX_REL}"); shown+=("-SandboxIniPath=${SANDBOX_REL}")
    fi
    if (( ${#mods[@]} > 0 )); then
        local m
        m="-Mods=$(IFS=';'; echo "${mods[*]}")"
        cmd+=("$m"); shown+=("$m")
        if [[ -n "$AF_MODIO_TOKEN" ]]; then
            cmd+=("-ModioToken=${AF_MODIO_TOKEN}" "-ModsDir=${MODS_DIR_WIN}")
            shown+=("-ModioToken=********" "-ModsDir=${MODS_DIR_WIN}")
        fi
        if [[ -n "$AF_MOD_INSTALL_TIMEOUT" ]]; then
            m="-ModInstallTimeout=$((10#$AF_MOD_INSTALL_TIMEOUT))"
            cmd+=("$m"); shown+=("$m")
        fi
        if [[ "$AF_MODS_OVERRIDE_WARNINGS" == true ]]; then
            cmd+=(-OverrideModWarnings); shown+=(-OverrideModWarnings)
        fi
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

    # With mods the query port opens only after they are installed; the
    # log watcher switches the state to `server` then.
    if (( ${#mods[@]} > 0 )); then state mods; else state server; fi
    forward_log
    cd "${SERVER_DIR}/AbioticFactor/Binaries/Win64"
    # exec keeps the server as tini's direct child (signals, exit code).
    exec "${cmd[@]}" >/dev/null 2> >(mask >&2)
}

case "${1:-run}" in
    run) run ;;
    healthcheck) healthcheck ;;
    mask) mask ;;   # stdin -> stdout with secrets masked (used by tests)
    watch) watch_log "" ;;   # log watcher on stdin, exits 8 on a refused mod set (tests)
    *) die "unknown command '$1' (expected: run, healthcheck, mask, watch)" 64 ;;
esac
