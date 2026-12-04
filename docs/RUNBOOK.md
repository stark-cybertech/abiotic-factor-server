# Runbook

Day-to-day operations: deploy, find your saves, back up, restore, update,
troubleshoot. For *why* things are set up this way, see
[HARDENING.md](HARDENING.md). For every setting, see the
[configuration table](../README.md#configuration).

Commands use `docker`. With Podman, replace `docker` with `podman`; they
work unchanged.

## Contents

1. [Before you start](#1-before-you-start)
2. [Deploy with `docker run`](#2-deploy-with-docker-run)
3. [Deploy with Docker Compose](#3-deploy-with-docker-compose)
4. [Deploy on NixOS](#4-deploy-on-nixos)
5. [Where your saves are](#5-where-your-saves-are)
6. [Backup and restore](#6-backup-and-restore)
7. [Updating](#7-updating)
8. [Everyday operations](#8-everyday-operations)
9. [Troubleshooting](#9-troubleshooting)
10. [Removing everything](#10-removing-everything)

---

## 1. Before you start

| Need | Value |
|---|---|
| CPU | x86-64 (amd64). ARM is not supported. |
| Disk | ~4.5 GB free in the data volume (3.3 GB server + 0.8 GB Wine prefix + saves). The launcher warns below 8 GB. |
| RAM | ~1.1 GB idle (measured, no players). Plan for more with players. |
| Ports | **7777/udp** (game) and **27015/udp** (Steam query), open inbound. |
| Network | Outbound internet to Steam, for the download and for every update. |

Pick a server name and passwords:

- **Server password** (`AF_SERVER_PASSWORD`): players need it to join. Leave
  it empty for an open server.
- **Admin password** (`AF_ADMIN_PASSWORD`): a player who types it in-game
  becomes an admin. Leave it empty to disable.
- Passwords must not contain spaces or quotes.

## 2. Deploy with `docker run`

```sh
docker run -d --name abiotic-factor --restart unless-stopped \
  --read-only --tmpfs /tmp --cap-drop=ALL \
  --security-opt=no-new-privileges --user 10000:10000 \
  -p 7777:7777/udp -p 27015:27015/udp \
  -v abiotic-data:/data \
  --env-file abiotic.env \
  ghcr.io/stark-cybertech/abiotic-factor-server:latest
```

With `abiotic.env` (keeps the passwords out of your shell history;
`chmod 600 abiotic.env`):

```sh
AF_SERVER_NAME=My Abiotic Factor Server
AF_SERVER_PASSWORD=change-me
AF_ADMIN_PASSWORD=also-change-me
```

`--env-file` takes values literally: no quotes around the name.

Then follow the log:

```sh
docker logs -f abiotic-factor
```

What you should see:

1. The launcher validates the configuration.
2. `First start: downloading about 3.5 GB ...`. This takes a few minutes,
   depending on your connection.
3. It creates the Wine prefix (under a minute).
4. `Starting: wine .../AbioticFactorServer-Win64-Shipping.exe ...`, with the
   passwords shown as `********`.
5. **`Session creation completed`**: the server is up.

`docker ps` shows `healthy` once the server answers Steam queries.

**Bind mount instead of a named volume?** For example, `-v /srv/abiotic:/data`.
The directory must be writable by UID 10000, and the container never changes
ownership itself:

```sh
sudo mkdir -p /srv/abiotic && sudo chown 10000:10000 /srv/abiotic        # rootful Docker
podman unshare chown 10000:10000 /srv/abiotic                            # rootless Podman, or:
#   keep your own ownership and add  --userns=keep-id:uid=10000,gid=10000
```

If you get this wrong, the container exits with code 3 and prints these
same fixes.

## 3. Deploy with Docker Compose

```sh
mkdir abiotic-factor && cd abiotic-factor
curl -fsSLO https://raw.githubusercontent.com/stark-cybertech/abiotic-factor-server/main/compose.yaml
curl -fsSL -o .env https://raw.githubusercontent.com/stark-cybertech/abiotic-factor-server/main/.env.example
# optional, for managed sandbox settings (section 8):
curl -fsSLO https://raw.githubusercontent.com/stark-cybertech/abiotic-factor-server/main/SandboxSettings.ini.example
chmod 600 .env
$EDITOR .env
docker compose up -d
docker compose logs -f
```

Compose reads `.env` automatically. All hardening options are already in
`compose.yaml`; don't remove them, because the server needs none of the
privileges they take away.

- The data volume is named **`abiotic-factor_data`** (project name + `data`).
- To change the ports, set `AF_GAME_PORT` / `AF_QUERY_PORT` in `.env`. The
  port mappings follow automatically.
- After editing `.env`, run `docker compose up -d` again. It recreates the
  container; your data volume is kept.

## 4. Deploy on NixOS

The flake's module runs the **same image** with Podman through
`virtualisation.oci-containers`.

**Step 1: add the flake input and the module.**

```nix
# flake.nix
{
  inputs.abiotic-factor.url = "github:stark-cybertech/abiotic-factor-server";

  outputs = { nixpkgs, abiotic-factor, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        abiotic-factor.nixosModules.default
      ];
    };
  };
}
```

**Step 2: configure the service.**

```nix
# configuration.nix
{
  services.abiotic-factor = {
    enable = true;
    serverName = "My Abiotic Factor Server";
    maxPlayers = 6;
    openFirewall = true;                  # opens 7777/udp + 27015/udp
    environmentFile = "/run/secrets/abiotic-factor.env";
    # memoryMax = "8g";                   # optional Podman --memory limit
    # dataDir = "/var/lib/abiotic-factor"; # default
  };
}
```

**Step 3: create the password file.** It lives outside the Nix store.
Passwords are deliberately not module options, because anything you put in
Nix ends up in the world-readable store.

```sh
sudo install -d -m 0700 /run/secrets
sudo install -m 0400 /dev/stdin /run/secrets/abiotic-factor.env <<'EOF'
AF_SERVER_PASSWORD=change-me
AF_ADMIN_PASSWORD=also-change-me
EOF
```

`/run` is cleared on reboot. For a permanent setup, use agenix or
sops-nix, for example `environmentFile = config.age.secrets.abiotic-factor.path;`,
or a path under `/etc` or `/var/lib` with mode 0400.

**Step 4: deploy.**

```sh
sudo nixos-rebuild switch --flake .#myhost
journalctl -fu podman-abiotic-factor
```

| Thing | Where |
|---|---|
| systemd unit | `podman-abiotic-factor.service` |
| Logs | `journalctl -u podman-abiotic-factor` |
| Data | `/var/lib/abiotic-factor` (created 10000:10000 by systemd-tmpfiles) |
| Status | `sudo podman ps`, `sudo podman healthcheck run abiotic-factor` |
| Extra launch parameters | `extraArgs = [ "-PlatformLimited=PC" ];` |
| Sandbox settings | `sandboxSettings = { GameDifficulty = 2; };` (section 8) |

## 5. Where your saves are

Inside the container, everything writable is in `/data`:

```
/data/
├── server/                              ← game server from Steam (re-downloadable)
│   └── AbioticFactor/
│       └── Saved/                       ← BACK THIS UP
│           ├── SaveGames/Server/
│           │   ├── Worlds/<world>/      ← world save (AF_WORLD_SAVE_NAME, default "Cascade")
│           │   │   └── SandboxSettings.ini   ← difficulty, loot, etc. for this world
│           │   ├── Backups/             ← the game's own rotating save backups
│           │   └── Admin.ini            ← admin list (players by Steam ID)
│           ├── Config/WindowsServer/    ← engine settings (Settings.ini, GameUserSettings.ini)
│           ├── Config/Managed/          ← installed copy of AF_SANDBOX_INI (replaced on every start)
│           └── Logs/                    ← AbioticFactor.log (+ one backup per start)
├── wine/                                ← Wine prefix (re-created if deleted)
│   └── drive_c/modio/                   ← downloaded mods (fetched again on every start)
├── backups/mod-changes/<world>/<time>/  ← world copies taken when the mod list changed
└── .af-mods/<world>.list                ← the mod list last started with
```

`Worlds/` and `Backups/` appear once the server has saved for the first time.

**Only `Saved/` matters** (plus `backups/` if you want to keep the
mod-change copies). You can always delete and re-download `server/`
(everything except `Saved/`) and `wine/`.

Where that is on the host:

| Deployment | Host path |
|---|---|
| `docker run`, rootful Docker | `/var/lib/docker/volumes/abiotic-data/_data` |
| Compose, rootful Docker | `/var/lib/docker/volumes/abiotic-factor_data/_data` |
| Rootless Podman | `~/.local/share/containers/storage/volumes/<volume>/_data` (files are owned by a sub-UID; use `podman unshare` to edit them) |
| Bind mount | the directory you mounted |
| NixOS module | `/var/lib/abiotic-factor` (or `dataDir`) |

To find the path of any volume:
`docker volume inspect abiotic-data --format '{{ .Mountpoint }}'`

> **The log file contains your passwords and mod.io token.** The game writes
> its own command line, secrets included, to `Saved/Logs/AbioticFactor.log`. Container
> logs (`docker logs`, `journalctl`) are masked, but the file in the volume
> is not. Keep backups private.

## 6. Backup and restore

**When to back up.** The server cannot be shut down gracefully, so it does
not save on stop. It autosaves on its own; the community reports every 30
minutes. The safest backup is taken **with the server stopped**, shortly
after an autosave. Copying while it runs can catch a half-written save.

The commands below use the image itself as a helper. They run as UID 10000
and stream a tarball through stdout and stdin. That avoids any ownership
problems and works the same with rootful Docker, rootless Docker and
rootless Podman. Replace `abiotic-data` with `abiotic-factor_data` for
Compose.

**Back up:**

```sh
IMG=ghcr.io/stark-cybertech/abiotic-factor-server:latest
docker stop abiotic-factor            # or: docker compose stop
docker run --rm --user 10000:10000 -v abiotic-data:/data:ro --entrypoint tar "$IMG" \
  -czf - -C /data/server/AbioticFactor Saved > "abiotic-saved-$(date +%F).tgz"
docker start abiotic-factor           # or: docker compose start
```

**Restore** (this overwrites files of the same name in `Saved/`):

```sh
docker stop abiotic-factor
docker run --rm -i --user 10000:10000 -v abiotic-data:/data --entrypoint tar "$IMG" \
  -xzf - -C /data/server/AbioticFactor < abiotic-saved-2026-11-17.tgz
docker start abiotic-factor
```

**NixOS** (as root, on the host directory):

```sh
sudo systemctl stop podman-abiotic-factor
sudo tar -czf "abiotic-saved-$(date +%F).tgz" -C /var/lib/abiotic-factor/server/AbioticFactor Saved
sudo systemctl start podman-abiotic-factor
# restore: stop, then
sudo tar -xzf abiotic-saved-2026-11-17.tgz -C /var/lib/abiotic-factor/server/AbioticFactor
sudo chown -R 10000:10000 /var/lib/abiotic-factor/server/AbioticFactor/Saved
```

**Rolling back to one of the game's own backups.** Stop the server, then
copy the wanted copy from `Saved/SaveGames/Server/Backups/` over
`Worlds/<world>/`.

**Bringing in an existing world** (from another server or host): stop the
server, then put the world folder at
`Saved/SaveGames/Server/Worlds/<name>/`. Use the restore command above with
a tarball that has this layout. Then set `AF_WORLD_SAVE_NAME=<name>`. This
is untested here; keep a copy of the original.

## 7. Updating

There are two things to update, and they are independent.

**The game server (from Steam).** With `AF_AUTO_UPDATE=true` (the default),
every start checks Steam and downloads only what changed. To update, restart:

```sh
docker restart abiotic-factor        # or: docker compose restart
sudo systemctl restart podman-abiotic-factor   # NixOS
```

If clients say the server version doesn't match, restart it. After a
crash or a disk problem, start once with `AF_VALIDATE_FILES=true` to
checksum every file, then set it back to `false`.

**The container image** (Wine, Debian, launcher fixes):

```sh
# docker run: pull, then recreate with the same command as in section 2
docker pull ghcr.io/stark-cybertech/abiotic-factor-server:latest
docker rm -f abiotic-factor
docker run -d --name abiotic-factor ...        # same flags as before

# Compose
docker compose pull && docker compose up -d

# NixOS: the module pins a release tag; update the flake input
nix flake update abiotic-factor
sudo nixos-rebuild switch --flake .#myhost
```

Recreating the container keeps the volume, and with it your saves and the
downloaded server. To pin a version instead of `latest`, use a release tag
such as `:0.1` (minor) or `:0.1.0` (exact).

## 8. Everyday operations

| Task | Docker | Compose | NixOS |
|---|---|---|---|
| Status / health | `docker ps` | `docker compose ps` | `systemctl status podman-abiotic-factor` |
| Follow logs | `docker logs -f abiotic-factor` | `docker compose logs -f` | `journalctl -fu podman-abiotic-factor` |
| Stop | `docker stop abiotic-factor` | `docker compose stop` | `systemctl stop podman-abiotic-factor` |
| Start | `docker start abiotic-factor` | `docker compose start` | `systemctl start podman-abiotic-factor` |
| Change a setting | recreate with new `-e` / env file | edit `.env`, `docker compose up -d` | edit config, `nixos-rebuild switch` |
| Health check now | `docker inspect --format '{{.State.Health.Status}}' abiotic-factor` | same, with the compose container name | `sudo podman healthcheck run abiotic-factor` |

**Stopping loses unsaved progress.** No signal makes the server save. Stop
it when nobody is playing, ideally just after an autosave. It stops within
a few seconds.

### Sandbox settings

Difficulty, loot respawn and so on. Every key is in the
[official list](https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Technical-%E2%80%90-Sandbox-Options)
and in `SandboxSettings.ini.example` (all 49, with defaults). Any change
needs a restart, and **stopping loses unsaved progress** (see above).

**Managed (recommended).** The file lives with your config and wins on
every start; in-game sandbox changes are replaced.

| | Compose | `docker run` | NixOS |
|---|---|---|---|
| Set up | `cp SandboxSettings.ini.example SandboxSettings.ini`, uncomment its volume in `compose.yaml`, add `AF_SANDBOX_INI=/config/SandboxSettings.ini` to `.env` | add `-v "$PWD/SandboxSettings.ini:/config/SandboxSettings.ini:ro" -e AF_SANDBOX_INI=/config/SandboxSettings.ini` | `sandboxSettings = { GameDifficulty = 2; ... };` |
| Change a value | edit the file, `docker compose restart` | edit the file, `docker restart abiotic-factor` | edit config, `nixos-rebuild switch` (restarts) |
| Go back to unmanaged | empty `AF_SANDBOX_INI`, `docker compose up -d` | recreate without the two flags | `sandboxSettings = null;` (the default) |

The launcher logs `Sandbox settings: ... (sha256 ...)` on each start and
passes `-SandboxIniPath=Config/Managed/SandboxSettings.ini`. If the file is
missing, a directory, unreadable or malformed, the container exits with
code 2 and says what is wrong.

**Switching an existing world to managed:** start from the world's current
file instead of the example, so nothing changes by surprise:

```sh
docker compose stop
docker compose run --rm --no-deps --entrypoint cat server \
  /data/server/AbioticFactor/Saved/SaveGames/Server/Worlds/Cascade/SandboxSettings.ini \
  > SandboxSettings.ini
```

(Use your `AF_WORLD_SAVE_NAME` instead of `Cascade`. On NixOS, copy the
values from `/var/lib/abiotic-factor/server/AbioticFactor/Saved/SaveGames/Server/Worlds/<world>/SandboxSettings.ini`
into `sandboxSettings`, or point `sandboxSettingsFile` at a copy of it.)

**Unmanaged.** With `AF_SANDBOX_INI` empty, stop the server, edit
`Saved/SaveGames/Server/Worlds/<world>/SandboxSettings.ini`, then start it
again. To edit files in a named volume, use a helper container:

```sh
docker run --rm -it --user 10000:10000 -v abiotic-data:/data --entrypoint bash "$IMG"
```

That image has no editor. Use `cat > file <<'EOF'`, or edit on the host
path from section 5.

### Mods

Mods are listed by mod.io ID in `AF_MODS` (NixOS: `mods`); see the
[README](../README.md#mods) for the settings and how to get a token.

**Adding or removing mods.** Stop the server when nobody is playing,
change the list, start it. The launcher first copies the world to
`/data/backups/mod-changes/<world>/<time>/` (unless
`AF_MODS_BACKUP=false`) and logs `Mod list changed for world ...`. Then
the server downloads the mods (`Waiting for mods to finish installing`)
and logs `Server mods ready, N mounted.` before players can join. Players
are offered the mods when they join.

**Removing a mod deletes its items and buildings from the world.** If
that was a mistake, stop the server, put the mod back in the list, and
restore the copy taken before the change:

```sh
docker stop abiotic-factor
docker run --rm --user 10000:10000 -v abiotic-data:/data --entrypoint bash "$IMG" -c '
  ls /data/backups/mod-changes/Cascade/                     # pick a time, read its MODS.txt
  b=/data/backups/mod-changes/Cascade/<time>
  w=/data/server/AbioticFactor/Saved/SaveGames/Server/Worlds/Cascade
  rm -rf "$w" && cp -a "$b/Cascade" "$w"'
docker start abiotic-factor
```

Restore with the mod list named in that backup's `mods_before=` line.

**Updates.** Every start downloads the newest version of every mod; you
cannot pin one. After a **game** update, mods that were not updated for
it may fail. The server then refuses to start, and the launcher stops it
with `the server refused to start because a mod could not be installed
or loaded`. Your options:

1. Wait for the mod's author to update it, then restart.
2. Remove that mod from the list (its content leaves the world; the
   backup above is taken first).
3. Set `AF_MODS_OVERRIDE_WARNINGS=true` to start with the mods that did
   load. Content of the missing mod may be lost from the world when it
   saves.

With `restart: unless-stopped` (or on NixOS) a refused mod set restarts
the container over and over, downloading the mods each time; stop it
until you have chosen.

**The mod.io token expires after a year.** Create a new one and replace
`AF_MODIO_TOKEN`. Without a valid token, the mods that your mods depend
on are not found, and the server refuses to start.

**Admins:** set `AF_ADMIN_PASSWORD`, or add Steam IDs to
`Saved/SaveGames/Server/Admin.ini`.

**Several servers on one host:** give each its own container name, volume
and pair of ports (for example `AF_GAME_PORT=7778`, `AF_QUERY_PORT=27016`,
published as `-p 7778:7778/udp -p 27016:27016/udp`).

## 9. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Exits with **code 2** | Invalid configuration. The log lists every bad variable. |
| Exits with **code 3** | `/data` is not writable by UID 10000. The log prints the exact fix; see the bind mount note in section 2. |
| Exits with **code 4** | `AF_AUTO_UPDATE=false`, but the server was never downloaded. Start once with `true`. |
| Exits with **code 5** (`DepotDownloader failed`) | No outbound internet, Steam is down, or the disk is full. Check `df`, then retry. |
| Exits with **code 6** | Wine prefix creation failed. Delete `/data/wine` and start again. |
| Exits with **code 7** | The managed sandbox file could not be copied into `/data` (disk full?). |
| Exits with **code 8** | The world backup before a mod list change failed (disk full?). Free space, or set `AF_MODS_BACKUP=false`. |
| `the server refused to start because a mod ...` | A mod failed to download or load: wrong ID, removed from mod.io, not updated for the current game version, or an expired token. See [Mods](#mods). |
| `AF_MODS: '...' is not a mod.io mod ID` | Use the number from the mod's mod.io page, not its name. |
| `AF_SANDBOX_INI ... is a directory` | The host file for the bind mount did not exist, so Docker created a directory. Stop, delete that directory on the host, create the file, start again. |
| Sandbox changes made in-game are gone | `AF_SANDBOX_INI` is set: the managed file is installed on every start. Put the change in the file instead. |
| Not in the server browser | Wait a minute after `Session creation completed`. Check that **both** UDP ports are published with the same number on both sides, the host firewall, router port forwarding (CGNAT can't be forwarded), and the cloud provider's firewall. See the [README](../README.md#not-in-the-server-browser). |
| `unhealthy` | The server isn't answering Steam queries on `AF_QUERY_PORT`. Look for a crash in the log, then restart. |
| Restart loop after a game patch | Restart once more (to update), or start once with `AF_VALIDATE_FILES=true`. |
| Disk full | `server/` is 3.3 GB. With mods, each mod-change backup is a full copy of the world (5 are kept per world). Old logs in `Saved/Logs/` and the game's backups grow slowly; prune them. |

## 10. Removing everything

Back up first (section 6), then:

```sh
docker rm -f abiotic-factor && docker volume rm abiotic-data   # docker run
docker compose down -v                                         # Compose (-v deletes the volume!)
```

NixOS: set `enable = false`, rebuild, then `sudo rm -rf /var/lib/abiotic-factor`
if you want the data gone.
