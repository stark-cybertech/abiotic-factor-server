# Hardening decisions

Every flag and directive, whether it is kept or dropped, and why. "Tested"
means verified with a real server run (Debian Wine 10.0, rootless Podman
5.8) or by `tests/smoke.sh`. "Evaluated" means checked by reading or by
`nix flake check` only.

The rule: **hardening must never make the quick start harder.** Everything
below works with the copy-paste commands in the README.

## Image (Dockerfile)

| Directive | Status | Why |
|---|---|---|
| `debian:stable-slim@sha256:…` | kept | Digest pin makes builds reproducible; Renovate proposes bumps, CI smoke-tests them. |
| Debian's own `wine` / `wine64` (10.0) | kept | Works (tested: download, prefix, server start, Steam/EOS registration). The WineHQ repo was not needed. |
| 64-bit only, no `i386` multiarch | kept | The server is a Win64 binary. Saves several hundred MB. |
| `--no-install-recommends`, apt lists removed | kept | Size: 1064 MiB final (budget 1.5 GiB, enforced in CI). |
| Multi-stage DepotDownloader fetch | kept | `curl`/`unzip` stay in the build stage. Only the verified binary is copied. |
| `DEPOTDOWNLOADER_VERSION` + `SHA256` | kept | Pinned release, checksum verified with `sha256sum -c`; a mismatch fails the build (tested). |
| `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` | kept | DepotDownloader then needs no `libicu` (~35 MB). |
| Strip setuid/setgid bits (`find … -perm /6000 -exec chmod a-s`) | kept | Nothing needs privilege. With no setuid binaries, `no-new-privileges` is defence in depth rather than the only barrier. |
| `USER 10000:10000` | kept | Fixed, high UID that collides with no common host user. No root entrypoint, no `gosu`/`su-exec`, no `chown` at start. |
| `HOME=/data`, `WINEPREFIX=/data/wine` | kept | Everything writable is in one volume, so `--read-only` just works. |
| `VOLUME ["/data"]` | kept | Without `-v`, Docker still creates a writable anonymous volume, owned 10000 (copied from the image). Named volumes are initialised the same way, so the quick start needs no `chown`. |
| `tini` as PID 1 | kept | Forwards signals and reaps Wine's helper processes (`wineserver`, `services.exe`, …). |
| `EXPOSE 7777/udp 27015/udp` | kept | Documentation only. |
| `HEALTHCHECK` | kept | See below. |
| `STOPSIGNAL SIGINT` | **dropped** | Tested: SIGINT does not make the server save. See [Graceful stop](#graceful-stop). |
| `xvfb` | **dropped** | Tested: the server runs headless with no `DISPLAY`. |
| `winbind`, `cabextract`, winetricks, VC++ redist | **dropped** | Not needed (tested). Wine's built-in MSVC runtime is enough. |
| SteamCMD | **dropped** | Needs i386 libraries and a writable install dir. DepotDownloader does an anonymous download of app 2857200 without them. SteamCMD remains a manual fallback: `steamcmd +@sSteamCmdForcePlatformType windows +force_install_dir /data/server +login anonymous +app_update 2857200 validate +quit` from any SteamCMD container on the same volume. |
| OCI labels | kept | `source`, `version`, `licenses`, `description` (+ `title`, `url`). |

### Healthcheck

The Docker healthcheck sends a Steam `A2S_INFO` query to `AF_QUERY_PORT` on
localhost and reports healthy if anything answers. A process check alone
would miss a hung server. The query uses only bash's `/dev/udp` and
`read -t`, so no extra tool is in the image.

While the launcher is still downloading or creating the Wine prefix, the
check reports healthy as long as the launcher runs. A first download can
take longer than any sensible `start-period`, and an "unhealthy" restart
loop mid-download would never finish. After that, `--start-period=5m` covers
server boot (about 10 s in testing).

With mods, the server downloads them before it opens the query port (up
to `-ModInstallTimeout`, default 900 s). The launcher's log watcher keeps
the state at `mods` (healthy) until the server logs `Server mods ready`.
If that line never comes, the check starts querying the server once the
timeout plus 5 minutes has passed.

Podman's default OCI image format drops `HEALTHCHECK`: build locally with
`--format docker`. CI images (buildx) keep it.

## Runtime flags

| Flag (`docker run` / compose / NixOS) | Status | Why |
|---|---|---|
| `--read-only` / `read_only: true` | kept | Tested: Wine, DepotDownloader and the server write only to `/data` and `/tmp`. |
| `--tmpfs /tmp` | kept | Wine puts the `wineserver` socket in `/tmp` (4 KB used). Tested with Docker's defaults made explicit (`noexec,nosuid,nodev,size=64m`); Podman's default tmpfs is not `noexec`, so both cases are covered. |
| `--cap-drop=ALL` | kept | Ports are above 1024; no capability is used (smoke test checks `CapEff` = 0). |
| `--security-opt=no-new-privileges` | kept | Checked: `NoNewPrivs: 1`. |
| `--user 10000:10000` | kept | Same as the image default. Repeated so it holds even with an overridden image. |
| Default seccomp / AppArmor profiles | kept | Wine works under them (tested). Never use `seccomp=unconfined`. |
| `--userns=keep-id` (rootless Podman) | works | Tested with named volumes. `--userns=keep-id:uid=10000,gid=10000` makes a bind mount owned by your own user writable (tested). |
| `--userns=auto` (NixOS module) | **not enabled** | Rootless Podman here: `not enough unused IDs in user namespace` with the default 65536 subuid range, even with `size=10001`. Rootful (the NixOS module) needs a `containers` entry in `/etc/subuid`/`/etc/subgid`, which NixOS does not create by default. The bigger problem is that the container's UID 10000 would map to a random host UID, so the `dataDir` created 10000:10000 by tmpfiles would not be writable without `:U` (a chown, which this project avoids) or an idmapped mount. Not tested rootful (needs root). |
| Sandbox ini mount (`/config/SandboxSettings.ini:ro`) | optional | Only with `AF_SANDBOX_INI`. Read-only: the launcher copies it into `/data`, so the server can never write to your file and the root filesystem stays read-only. On NixOS the rendered file is in the Nix store (it holds no secrets). |
| Outbound network | needed | Steam (game download, server list), Epic Online Services, and, with `AF_MODS`, mod.io (`g-13105.modapi.io` and its download hosts). No inbound port beyond the two UDP ports. |
| `--privileged`, `network_mode: host` | never | Not needed. Host networking would also expose every Wine helper socket. |
| `--memory` | optional | NixOS `memoryMax`. Not set in compose by default (the right value depends on player count); add `mem_limit:` if you want one. |
| `--pids-limit` | optional | Not set by default. Measured: 16 processes, 92 threads when idle. A limit such as `pids_limit: 512` is safe if you want one. |
| Docker secrets / `*_FILE` variables | **not provided** | Out of scope for now. Passwords are plain env vars from `.env` / `environmentFile`. |

## Graceful stop

**Finding: the server cannot be stopped gracefully under Wine.** Tested with
the server idle, all hardening flags on:

| Method | Result |
|---|---|
| SIGTERM (`docker stop` default) | Exits immediately, code 143. No `LogExit`, no save. |
| SIGINT | Exits within 2 s with code 58 = `STATUS_CONTROL_C_EXIT` (`0xC000013A`): Wine delivered Ctrl-C, but the game registers no console control handler, so Windows' default handler killed it. Steam threads report "Illegal termination". |
| SIGINT + `-log` | Same (code 58). |
| SIGINT with a TTY (`-t`), with and without `-log` | Same (code 58). |
| `wine taskkill /PID <pid>` (WM_CLOSE) | "Could not find process": the server has no windows to close. |

The official documentation lists no RCON, console or shutdown command for
the dedicated server. What we therefore do:

- No custom `STOPSIGNAL`; plain SIGTERM.
- `stop_grace_period: 30s` (compose) and `--stop-timeout=30` (NixOS). The
  server exits within ~0.3–3 s; the rest covers `wineserver` teardown.
- Saves rely on the game's own autosave (community reports: every 30 min,
  with backups in `Saved/SaveGames/Server/Backups/`). The server checks the
  world save for corruption on start.
- Because the whole container stops, no orphaned `wineserver` can keep the
  query port busy (a common problem in bare-metal Linux guides).

If the developers add a shutdown command or signal handling, this is the
first thing to revisit.

## Logs and secrets

- The server writes its full log to `Saved/Logs/AbioticFactor.log` and,
  under Wine, a shorter copy to stdout. The launcher follows the file
  (`tail -F`, it is rotated at every start) and discards the stdout copy,
  so `docker logs` shows the complete log exactly once (tested: identical to
  the file). Wine's stderr is kept.
- **The game logs its own command line, passwords and mod.io token
  included.** Everything the launcher forwards goes through a literal,
  pure-bash mask (no secret in any process's argv). The launcher's own
  `Starting:` line is masked as well. Tested: 0 occurrences in
  `podman logs`. `-ModioToken=` in `AF_EXTRA_ARGS` is rejected, because
  extra arguments are not treated as secrets.
- The mod.io SDK logs request URLs with an `api_key=` parameter. That is
  the game's own public mod.io key, built into the game, not yours.
- Not fixable from the container, so documented in the README:
  - the log **file** in the volume contains the passwords (the game writes it);
  - the server's command line, passwords included, is visible in the host's
    process list (`ps`), because the game only takes passwords as flags.
    Mitigation: mount the host's `/proc` with `hidepid=invisible`;
  - `docker inspect` shows env vars to anyone with access to the engine.

## Game files never in the image

The server is downloaded at runtime into `/data/server` (it is not
redistributable). `tests/smoke.sh` extracts every layer of the built image
and fails on any `AbioticFactor/`, `.pak`, `.ucas`, `.utoc`, `Shipping.exe`
or `steamapps/` path. `.dockerignore` only allows `launcher.sh` into the
build context, so a local `/data` copy cannot be added by accident.

## Launch parameters

Verified against the official wiki (revision `c99aecc`, 2026-10-27):
[Launch Parameters](https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Technical-%E2%80%90-Launch-Parameters),
[Quickstart](https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Guide-%E2%80%90-Quickstart).

| Flag | Status | Why |
|---|---|---|
| `-useperfthreads` | kept | "currently recommended" by the wiki. |
| `-PORT`, `-QueryPort`, `-MaxServerPlayers`, `-SteamServerName`, `-WorldSaveName` | kept | From `AF_*`. Server names with spaces work (tested). |
| `-ServerPassword`, `-AdminPassword` | only if set | Omitted when empty (no password / admin-by-password disabled). |
| `-Mods`, `-ModInstallTimeout`, `-OverrideModWarnings` | only with `AF_MODS` | From the `AF_MODS*` variables (wiki, "Mods" section, 2026-10-26). Mod flags in `AF_EXTRA_ARGS` are rejected while `AF_MODS` is set. |
| `-ModioToken`, `-ModsDir=C:\modio` | only with `AF_MODS` and `AF_MODIO_TOKEN` | Tested under Wine 10.0, game 1.5: with a token, the default mods folder (`Saved\mod.io`) and any other path on `Z:` (Wine's view of the Linux filesystem) fail with `Could not create folder` (Windows error 4390), and the server refuses to start. A folder on `C:` (inside the Wine prefix in `/data`) works. The server downloads the mods again on every start anyway (mod.io's `state.json` stays empty), so keeping them in the prefix costs nothing. |
| `-SideloadMods` | **not supported** | Out of scope for now. |
| `-SandboxIniPath` | only with `AF_SANDBOX_INI` | Relative to `Saved/` per the Launch Parameters page; always `Config/Managed/SandboxSettings.ini`, the launcher's copy. Passing it in `AF_EXTRA_ARGS` as well is rejected. |
| `-NoAsyncLoadingThread` | **dropped** | The Quickstart example uses it, but the Launch Parameters page says it is "not currently recommended after server community feedback". Add it via `AF_EXTRA_ARGS` if you want it. |
| `-log`, `-newconsole` | **dropped** | They only open a console window; logs come from the file. |
| `-tcp` | **dropped** | Not in the official docs (from community Linux guides). Tested: the server registers with Steam and EOS without it. |
