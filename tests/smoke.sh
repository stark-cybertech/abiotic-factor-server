#!/usr/bin/env bash
# SC2015: `cond && ok .. || bad ..` is safe here, ok() always succeeds.
# SC2016: single-quoted scripts are meant to expand inside the container.
# shellcheck disable=SC2015,SC2016
# Smoke test: no game download, no published ports.
#
#   tests/smoke.sh [image]          (default image: abiotic-factor-server:dev)
#   CONTAINER_ENGINE=podman tests/smoke.sh
#
# Runs the image with every hardening flag from compose.yaml and checks the
# security properties and the launcher's validation / error paths.

set -euo pipefail

IMAGE="${1:-abiotic-factor-server:dev}"
ENGINE="${CONTAINER_ENGINE:-}"
if [[ -z "$ENGINE" ]]; then
    if command -v docker >/dev/null 2>&1; then ENGINE=docker; else ENGINE=podman; fi
fi
MAX_SIZE_BYTES="${MAX_SIZE_BYTES:-1610612736}"   # 1.5 GiB

HARDEN=(--read-only --tmpfs /tmp --cap-drop=ALL
        --security-opt=no-new-privileges --user 10000:10000)

VOL="af-smoke-$$"
pass=0; fail=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
indent() { while IFS= read -r l; do printf '        | %s\n' "$l"; done; }
cleanup() { "$ENGINE" volume rm -f "$VOL" >/dev/null 2>&1 || true; rm -rf "${TMP:-}"; }
trap cleanup EXIT
TMP="$(mktemp -d)"

run()    { "$ENGINE" run --rm "${HARDEN[@]}" "$@"; }
run_sh() { run --entrypoint /bin/sh "$@"; }

# expect <name> <exit-code> <grep-pattern> -- <run args...>
expect() {
    local name="$1" code="$2" pattern="$3"; shift 4
    local out rc=0
    out="$(run "$@" 2>&1)" || rc=$?
    if [[ "$rc" -eq "$code" ]] && grep -qE -- "$pattern" <<< "$out"; then
        ok "$name"
    else
        bad "$name (exit ${rc}, expected ${code}; wanted /${pattern}/)"
        tail -n 25 <<< "$out" | indent
    fi
}

echo "== engine: ${ENGINE}, image: ${IMAGE}"

echo "== image properties"
size="$("$ENGINE" image inspect "$IMAGE" --format '{{.Size}}')"
if (( size < MAX_SIZE_BYTES )); then ok "size $(( size / 1024 / 1024 )) MiB < $(( MAX_SIZE_BYTES / 1024 / 1024 )) MiB"
else bad "size $(( size / 1024 / 1024 )) MiB exceeds budget"; fi

cfg_user="$("$ENGINE" image inspect "$IMAGE" --format '{{.Config.User}}')"
[[ "$cfg_user" == "10000:10000" ]] && ok "USER is 10000:10000" || bad "USER is '${cfg_user}'"

hc="$("$ENGINE" image inspect "$IMAGE" --format '{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Test}}{{end}}' 2>/dev/null || true)"
[[ "$hc" == *healthcheck* ]] && ok "HEALTHCHECK present" \
    || bad "HEALTHCHECK missing (podman: build with --format docker)"

# Game files must never be in an image layer.
# No -q: Docker's save has no such flag (Podman's does); Podman's progress
# goes to stderr, Docker's save is silent.
"$ENGINE" save -o "$TMP/image.tar" "$IMAGE" >/dev/null
mkdir -p "$TMP/x" && tar -xf "$TMP/image.tar" -C "$TMP/x"
leaked="" layers=0 control=0
while IFS= read -r -d '' f; do
    if names="$(tar -tf "$f" 2>/dev/null)"; then
        layers=$((layers + 1))
        grep -q 'usr/local/bin/launcher\.sh$' <<< "$names" && control=1
        leaked+="$(grep -iE '(AbioticFactor/|\.pak$|\.ucas$|\.utoc$|Shipping\.exe$|steamapps/)' <<< "$names" || true)"
    fi
done < <(find "$TMP/x" -type f -size +0 -print0)
# Positive control: if the export format ever changes so that no layer can
# be listed, the scan must fail rather than pass on nothing.
if (( control == 0 )); then
    bad "layer scan could not read the layers (launcher.sh not found in ${layers} tar files)"
elif [[ -z "$leaked" ]]; then
    ok "no game files in any image layer (${layers} tar files scanned)"
else
    bad "game files in image layers:"; echo "$leaked" | head
fi
rm -rf "$TMP/x" "$TMP/image.tar"

echo "== runtime hardening"
out="$(run_sh "$IMAGE" -c 'id -u; id -g')"
[[ "$out" == $'10000\n10000' ]] && ok "runs as UID/GID 10000" || bad "id: ${out}"

out="$(run_sh "$IMAGE" -c 'touch /etc/x 2>/dev/null && echo writable || echo ro; touch /usr/local/bin/x 2>/dev/null && echo writable || echo ro')"
[[ "$out" == $'ro\nro' ]] && ok "root filesystem is read-only" || bad "rootfs: ${out}"

out="$(run_sh "$IMAGE" -c 'touch /tmp/x && touch /data/x && echo ok')"
[[ "$out" == ok ]] && ok "/tmp and /data are writable" || bad "writable dirs: ${out}"

out="$(run_sh "$IMAGE" -c 'grep -E "^Cap(Eff|Prm)" /proc/self/status | tr -s "\t " " "')"
[[ "$out" == $'CapPrm: 0000000000000000\nCapEff: 0000000000000000' ]] && ok "no capabilities" || bad "caps: ${out}"

out="$(run_sh "$IMAGE" -c 'grep NoNewPrivs /proc/self/status | tr -s "\t " " "')"
[[ "$out" == "NoNewPrivs: 1" ]] && ok "no_new_privs set" || bad "nnp: ${out}"

out="$(run_sh "$IMAGE" -c 'find / -xdev -type f -perm /6000 2>/dev/null | head -5')"
[[ -z "$out" ]] && ok "no setuid/setgid binaries" || bad "setuid: ${out}"

out="$(run_sh "$IMAGE" -c 'for t in curl wget unzip gcc make; do command -v $t; done; true')"
[[ -z "$out" ]] && ok "no curl/wget/build tools" || bad "tools present: ${out}"

"$ENGINE" image inspect "$IMAGE" --format '{{json .Config.Entrypoint}}' | grep -q tini \
    && ok "tini is the entrypoint (PID 1)" || bad "entrypoint is not tini"

echo "== launcher validation (bad input fails cleanly, exit 2)"
expect "AF_MAX_PLAYERS=99 rejected"   2 'AF_MAX_PLAYERS=.99. must be an integer from 1 to 24' -- -e AF_MAX_PLAYERS=99 "$IMAGE"
expect "AF_GAME_PORT=abc rejected"    2 'AF_GAME_PORT=.abc.'                             -- -e AF_GAME_PORT=abc "$IMAGE"
expect "equal ports rejected"         2 'must differ'                                    -- -e AF_GAME_PORT=27015 "$IMAGE"
expect "AF_AUTO_UPDATE=yes rejected"  2 "AF_AUTO_UPDATE='yes' must be 'true' or 'false'" -- -e AF_AUTO_UPDATE=yes "$IMAGE"
expect "bad world name rejected"      2 'AF_WORLD_SAVE_NAME'                             -- -e AF_WORLD_SAVE_NAME=../x "$IMAGE"
expect "all errors listed at once"    2 'AF_MAX_PLAYERS.*' -- -e AF_MAX_PLAYERS=0 -e AF_QUERY_PORT=1 "$IMAGE"

out="$(run -e 'AF_SERVER_PASSWORD=sec ret-SENTINEL' "$IMAGE" 2>&1 || true)"
if grep -q 'AF_SERVER_PASSWORD must not contain spaces' <<< "$out" && ! grep -q SENTINEL <<< "$out"; then
    ok "bad password rejected without echoing it"
else bad "password validation: ${out}"; fi

echo "== /data permission errors (exit 3, helpful message)"
expect "read-only /data explained" 3 'chown -R 10000:10000' -- --tmpfs /data:ro "$IMAGE"
# A fresh host directory is owned by the invoking user (root inside rootless
# Podman, the runner's UID under Docker): never UID 10000.
mkdir -p "$TMP/foreign" && chmod 0755 "$TMP/foreign"
expect "foreign-owned bind mount explained" 3 'userns=keep-id:uid=10000,gid=10000' -- -v "$TMP/foreign:/data" "$IMAGE"

echo "== stub game directory (AF_AUTO_UPDATE=false, AF_DRY_RUN=true)"
"$ENGINE" volume create "$VOL" >/dev/null
expect "missing server explained" 4 'Start once with AF_AUTO_UPDATE=true to download it\.$' -- \
    -v "$VOL:/data" -e AF_AUTO_UPDATE=false "$IMAGE"

run_sh -v "$VOL:/data" "$IMAGE" -c \
  'd=/data/server/AbioticFactor/Binaries/Win64; mkdir -p $d && printf stub > $d/AbioticFactorServer-Win64-Shipping.exe'

out="$(run -v "$VOL:/data" -e AF_AUTO_UPDATE=false -e AF_DRY_RUN=true \
        -e AF_SERVER_NAME='Smoke Test Server' \
        -e AF_SERVER_PASSWORD=pw-SENTINEL1 -e AF_ADMIN_PASSWORD=pw-SENTINEL2 \
        "$IMAGE" 2>&1)" && rc=0 || rc=$?
if [[ $rc -eq 0 ]] && grep -q 'Creating Wine prefix' <<< "$out"; then ok "Wine prefix created under full hardening"
else bad "prefix creation (exit ${rc})"; tail -n 25 <<< "$out" | indent; fi
grep -q -- '-SteamServerName=Smoke Test Server' <<< "$out" && ok "command line built" || bad "command line: ${out}"
if grep -q -- '-ServerPassword=\*\*\*\*\*\*\*\*' <<< "$out" && grep -q -- '-AdminPassword=\*\*\*\*\*\*\*\*' <<< "$out" \
   && ! grep -q SENTINEL <<< "$out"; then ok "passwords masked in logs"
else bad "password masking"; fi

# The game logs its own command line, passwords included; the launcher
# masks everything it forwards. Glob/regex characters must match literally.
out="$(printf 'LogInit: Command Line: -ServerPassword=p*[a]s.s -AdminPassword=adm-p*[a]s.s\nplain p line\n' \
       | run -i --entrypoint /usr/local/bin/launcher.sh \
           -e 'AF_SERVER_PASSWORD=p*[a]s.s' -e 'AF_ADMIN_PASSWORD=adm-p*[a]s.s' "$IMAGE" mask)"
if [[ "$out" == $'LogInit: Command Line: -ServerPassword=******** -AdminPassword=********\nplain p line' ]]; then
    ok "forwarded server output is masked (literal match)"
else bad "mask output: ${out}"; fi

out="$(run_sh -v "$VOL:/data" "$IMAGE" -c 'test -f /data/wine/system.reg && stat -c %u:%g /data/wine')"
[[ "$out" == "10000:10000" ]] && ok "prefix persisted in /data/wine, owned 10000" || bad "prefix: ${out}"

echo "== managed sandbox settings (AF_SANDBOX_INI)"
SB=/config/SandboxSettings.ini
SB_COPY=/data/server/AbioticFactor/Saved/Config/Managed/SandboxSettings.ini
sb() { printf '%b' "$2" > "$TMP/$1"; chmod 0644 "$TMP/$1"; }
sb good.ini   '[SandboxSettings]\n; comment\nGameDifficulty=2\nLootRespawnEnabled=True\n'
sb crlf.ini   '[SandboxSettings]\r\nGameDifficulty=3\r\n'
sb nohdr.ini  'GameDifficulty=2\n'
sb badline.ini '[SandboxSettings]\nGameDifficulty=2\nthis is not a setting\n'
sb empty.ini  ''
mkdir -p "$TMP/sbdir"

expect "missing ini file explained"   2 "AF_SANDBOX_INI='/config/SandboxSettings.ini' does not exist" -- -e AF_SANDBOX_INI=$SB "$IMAGE"
expect "ini directory explained"      2 'is a directory, not a file'  -- -v "$TMP/sbdir:$SB:ro" -e AF_SANDBOX_INI=$SB "$IMAGE"
expect "relative ini path rejected"   2 'must be an absolute path'    -- -e AF_SANDBOX_INI=config/x.ini "$IMAGE"
expect "empty ini rejected"           2 'is empty'                    -- -v "$TMP/empty.ini:$SB:ro" -e AF_SANDBOX_INI=$SB "$IMAGE"
expect "ini without header rejected"  2 'no \[SandboxSettings\] header' -- -v "$TMP/nohdr.ini:$SB:ro" -e AF_SANDBOX_INI=$SB "$IMAGE"
expect "malformed ini line rejected"  2 'line 3: not Key=Value'       -- -v "$TMP/badline.ini:$SB:ro" -e AF_SANDBOX_INI=$SB "$IMAGE"
expect "-SandboxIniPath conflict rejected" 2 'AF_EXTRA_ARGS contains -SandboxIniPath=' -- \
    -v "$TMP/good.ini:$SB:ro" -e AF_SANDBOX_INI=$SB -e AF_EXTRA_ARGS=-sandboxinipath=x.ini "$IMAGE"

sbrun() { run -v "$VOL:/data" -v "$TMP/$1:$SB:ro" -e AF_SANDBOX_INI=$SB \
              -e AF_AUTO_UPDATE=false -e AF_DRY_RUN=true "$IMAGE" 2>&1; }
out="$(sbrun good.ini)" && rc=0 || rc=$?
if [[ $rc -eq 0 ]] && grep -q -- '-SandboxIniPath=Config/Managed/SandboxSettings.ini' <<< "$out"; then
    ok "valid ini adds -SandboxIniPath"
else bad "valid ini (exit ${rc})"; tail -n 25 <<< "$out" | indent; fi
out="$(run_sh -v "$VOL:/data" "$IMAGE" -c "cat $SB_COPY")"
[[ "$out" == "$(cat "$TMP/good.ini")" ]] && ok "ini installed into Saved/Config/Managed" || bad "installed ini: ${out}"
# The server may rewrite its copy; the mounted file must win on every start.
run_sh -v "$VOL:/data" "$IMAGE" -c "echo GameDifficulty=1 > $SB_COPY"
sbrun good.ini >/dev/null || true
out="$(run_sh -v "$VOL:/data" "$IMAGE" -c "cat $SB_COPY")"
[[ "$out" == "$(cat "$TMP/good.ini")" ]] && ok "installed ini replaced on every start" || bad "ini not restored: ${out}"
out="$(sbrun crlf.ini)" && rc=0 || rc=$?
[[ $rc -eq 0 ]] && ok "CRLF ini accepted" || { bad "CRLF ini (exit ${rc})"; tail -n 15 <<< "$out" | indent; }
out="$(run -v "$VOL:/data" -e AF_AUTO_UPDATE=false -e AF_DRY_RUN=true "$IMAGE" 2>&1)" || true
! grep -q -- '-SandboxIniPath' <<< "$out" && ok "no -SandboxIniPath when AF_SANDBOX_INI is unset" \
    || bad "-SandboxIniPath passed without AF_SANDBOX_INI"

if [[ "$ENGINE" == podman ]]; then
    echo "== rootless podman --userns=keep-id"
    out="$(run --userns=keep-id -v "$VOL:/data" -e AF_AUTO_UPDATE=false -e AF_DRY_RUN=true "$IMAGE" 2>&1)" && rc=0 || rc=$?
    [[ $rc -eq 0 ]] && ok "--userns=keep-id works" || { bad "--userns=keep-id (exit ${rc})"; tail -n 15 <<< "$out"; }
    bind="$TMP/bind"; mkdir -p "$bind"
    out="$(run --userns=keep-id:uid=10000,gid=10000 -v "$bind:/data" -e AF_AUTO_UPDATE=false "$IMAGE" 2>&1)" && rc=0 || rc=$?
    [[ $rc -eq 4 ]] && ok "keep-id:uid=10000 bind mount is writable" || { bad "keep-id bind mount (exit ${rc})"; tail -n 15 <<< "$out"; }
fi

echo "== healthcheck"
out="$(run --entrypoint /usr/local/bin/launcher.sh "$IMAGE" healthcheck 2>&1)" && rc=0 || rc=$?
[[ $rc -eq 1 ]] && ok "healthcheck fails when nothing runs" || bad "healthcheck (exit ${rc}): ${out}"

echo
echo "== ${pass} passed, ${fail} failed"
(( fail == 0 ))
