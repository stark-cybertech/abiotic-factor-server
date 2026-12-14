# Abiotic Factor dedicated server (hardened container)

> **About this project:** most of the code and documentation here was
> written by Claude (Anthropic's AI model), with human direction and
> testing. It is a personal project, shared as-is and without support.
> It may contain mistakes; read the code before relying on it. Issues and
> pull requests may not get an answer.

> **Legal note:** this image contains no game files. The Abiotic Factor
> dedicated server (Steam app 2857200) is downloaded from Steam, anonymously,
> into your data volume on first start. Abiotic Factor is © Deep Field Games /
> Playstack; this project is not affiliated with them.

Runs the Windows-only dedicated server on Linux through Wine, as a container
that aims to need as little privilege as possible:

- it runs as a fixed non-root user (UID/GID 10000), and setuid/setgid bits
  are removed from the image;
- it has been run with a read-only root filesystem, all capabilities
  dropped, `no-new-privileges`, and under rootless Podman;
- Renovate is set up to propose updates for the base image and
  DepotDownloader, which CI builds and smoke-tests.

**Why non-root?** Many server images run the game and Wine as root. The
game is a large, closed-source Windows binary, so a bug in its network code
would give an attacker root inside the container. Running as an
unprivileged user limits what such a bug could reach to the data volume,
reducing (not removing) the risk. In testing, the server did not need any
privileges.

Image: `ghcr.io/stark-cybertech/abiotic-factor-server` (amd64 only).
Ports: **7777/udp** (game) and **27015/udp** (Steam query).
Disk: about 4.5 GB in the data volume (3.3 GB server + 0.8 GB Wine prefix +
saves). RAM: the idle server used about 1.1 GB in testing (no players);
plan for more with players.

## Quick start

### docker run

```sh
docker run -d --name abiotic-factor --restart unless-stopped \
  --read-only --tmpfs /tmp --cap-drop=ALL \
  --security-opt=no-new-privileges --user 10000:10000 \
  -p 7777:7777/udp -p 27015:27015/udp \
  -v abiotic-data:/data \
  -e AF_SERVER_NAME="My Abiotic Factor Server" \
  -e AF_SERVER_PASSWORD=change-me \
  ghcr.io/stark-cybertech/abiotic-factor-server:latest

docker logs -f abiotic-factor
```

The first start downloads the server (a few minutes, depending on your
connection). It is ready when the log shows
`Session creation completed`. To keep the password out of your shell
history, put the `AF_*` lines in a file and use `--env-file` instead of `-e`.

### Docker Compose

```sh
curl -fsSLO https://raw.githubusercontent.com/stark-cybertech/abiotic-factor-server/main/compose.yaml
curl -fsSL -o .env https://raw.githubusercontent.com/stark-cybertech/abiotic-factor-server/main/.env.example
$EDITOR .env          # server name, passwords
docker compose up -d
docker compose logs -f
```

[`compose.yaml`](compose.yaml) is the reference deployment, with all
hardening options on. Every one of them is explained in
[docs/HARDENING.md](docs/HARDENING.md).

Step-by-step deployment, backups, restores and updates:
**[docs/RUNBOOK.md](docs/RUNBOOK.md)**.

### NixOS

The flake provides a module that runs **the same image** through
`virtualisation.oci-containers` (Podman by default), with the same hardening.

```nix
# flake.nix
{
  inputs.abiotic-factor.url = "github:stark-cybertech/abiotic-factor-server";

  outputs = { nixpkgs, abiotic-factor, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        abiotic-factor.nixosModules.default
        {
          services.abiotic-factor = {
            enable = true;
            serverName = "My Abiotic Factor Server";
            openFirewall = true;
            environmentFile = "/run/secrets/abiotic-factor.env";
          };
        }
      ];
    };
  };
}
```

Passwords are deliberately **not** module options: anything set in Nix ends
up in the world-readable Nix store. Put them in the file named by
`environmentFile` (a path string; it is read by Podman when the container
starts and never copied into the store):

```sh
# /run/secrets/abiotic-factor.env  (mode 0400, owner root)
AF_SERVER_PASSWORD=change-me
AF_ADMIN_PASSWORD=also-change-me
AF_MODIO_TOKEN=eyJ...          # only if you use mods
```

Files decrypted by agenix or sops-nix work as-is, e.g.
`environmentFile = config.age.secrets.abiotic-factor.path;`.

The data directory (`/var/lib/abiotic-factor` by default) is created with
owner 10000:10000 by systemd-tmpfiles. The unit is
`podman-abiotic-factor.service`; logs are in `journalctl -u podman-abiotic-factor`.

## Configuration

All configuration is through environment variables. The intent is to keep
the names stable; a rename would come with a major version bump.

| Variable | Default | NixOS option | Description |
|---|---|---|---|
| `AF_SERVER_NAME` | `Abiotic Factor Server` | `serverName` | Name in the server browser. Max 63 characters, no `"`. |
| `AF_SERVER_PASSWORD` | *(empty: no password)* | — (use `environmentFile`) | Password to join. No spaces or quotes. |
| `AF_ADMIN_PASSWORD` | *(empty: disabled)* | — (use `environmentFile`) | Lets players become admin in-game by typing it. Separate from the server password. |
| `AF_MAX_PLAYERS` | `6` | `maxPlayers` | 1–24. More than 6 is not recommended by the developers. |
| `AF_GAME_PORT` | `7777` | `ports.game` | Game port (UDP). Publish it with the same number on the host. |
| `AF_QUERY_PORT` | `27015` | `ports.query` | Steam query port (UDP). Same rule. |
| `AF_WORLD_SAVE_NAME` | `Cascade` | `worldSaveName` | World save folder. Letters, digits, `_`, `-`. |
| `AF_AUTO_UPDATE` | `true` | `autoUpdate` | Update the server from Steam on every start. |
| `AF_VALIDATE_FILES` | `false` | `validateFiles` | Checksum every game file during the update (slow; use after a crash or disk problem). |
| `AF_EXTRA_ARGS` | *(empty)* | `extraArgs` (list) | Extra [launch parameters](https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Technical-%E2%80%90-Launch-Parameters), whitespace separated, e.g. `-PlatformLimited=PC`. No quoting. |
| `AF_SANDBOX_INI` | *(empty: per-world file)* | `sandboxSettings` (attrs) or `sandboxSettingsFile` | Path **inside the container** of a managed `SandboxSettings.ini`, normally `/config/SandboxSettings.ini`. See [Sandbox settings](#sandbox-settings). |
| `AF_MODS` | *(empty: no mods)* | `mods` (list of ints) | mod.io mod IDs, separated by `;`, `,` or spaces. See [Mods](#mods). |
| `AF_MODIO_TOKEN` | *(empty)* | — (use `environmentFile`) | mod.io access token (read-only is enough). Needed to download the mods your mods depend on. A secret: masked like the passwords. |
| `AF_MODS_BACKUP` | `true` | `modsBackup` | Copy the world to `/data/backups/mod-changes/` before the first start with a different mod list. |
| `AF_MOD_INSTALL_TIMEOUT` | *(empty: 900)* | `modInstallTimeout` | Seconds the server waits for mod downloads, 60–7200. |
| `AF_MODS_OVERRIDE_WARNINGS` | `false` | `overrideModWarnings` | Start even if some mods failed to install or load. |
| `AF_DRY_RUN` | `false` | via `extraEnvironment` | Do everything except start the server, then exit. For testing. |

NixOS-only options: `enable`, `image` (default: this flake's pinned release
tag), `openFirewall` (default `false`), `environmentFile`, `dataDir`,
`extraEnvironment`, `memoryMax` (Podman `--memory`, e.g. `"8g"`),
`sandboxSettings`, `sandboxSettingsFile` (see below).

Invalid values stop the container at start with a message listing every
problem. The launcher tries to keep passwords out of the container log: it masks
them in its own output and in the server log it forwards (the game logs
its own command line). See [Security notes](#security-notes) for where
they can still appear.

Admins without a password go in
`/data/server/AbioticFactor/Saved/SaveGames/Server/Admin.ini`.

### Sandbox settings

Difficulty, loot respawn, enemy and survival multipliers and so on are
*sandbox settings*, kept in a `SandboxSettings.ini`. Every key, with its
range, is in the
[official list](https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Technical-%E2%80%90-Sandbox-Options);
[`SandboxSettings.ini.example`](SandboxSettings.ini.example) has all 49
with their defaults. There are two ways to handle them:

- **Unmanaged (default, `AF_SANDBOX_INI` empty).** The server uses the
  world's own file,
  `/data/server/AbioticFactor/Saved/SaveGames/Server/Worlds/<world>/SandboxSettings.ini`.
  Edit it by hand while the server is stopped
  ([runbook](docs/RUNBOOK.md#sandbox-settings)).
- **Managed (`AF_SANDBOX_INI` set).** You keep the file next to your
  config and mount it read-only. On every start the launcher checks it
  (a `[SandboxSettings]` header and `Key=Value` lines; errors stop the
  container with exit code 2), copies it to
  `Saved/Config/Managed/SandboxSettings.ini` and starts the server with
  `-SandboxIniPath=Config/Managed/SandboxSettings.ini`. Your file
  takes precedence: changes made in-game are replaced at the next start. The world's
  own file is left untouched, so unsetting `AF_SANDBOX_INI` goes back to it.

Docker Compose:

```sh
cp SandboxSettings.ini.example SandboxSettings.ini   # then edit it
# compose.yaml: uncomment  - ./SandboxSettings.ini:/config/SandboxSettings.ini:ro
echo AF_SANDBOX_INI=/config/SandboxSettings.ini >> .env
docker compose up -d                                  # restart after each edit
```

Create the file **before** starting: if a bind-mounted file is missing,
Docker mounts an empty directory instead (the launcher detects this and
says how to fix it). With `docker run`, add
`-v "$PWD/SandboxSettings.ini:/config/SandboxSettings.ini:ro" -e AF_SANDBOX_INI=/config/SandboxSettings.ini`.
The file must be readable by UID 10000 (`chmod 0644` is enough).

NixOS:

```nix
services.abiotic-factor.sandboxSettings = {
  GameDifficulty = 2;            # 1 Normal, 2 Hard, 3 Apocalyptic
  LootRespawnEnabled = true;     # written as True
  EnemySpawnRate = 1.5;
  DayNightCycleSpeedMultiplier = 0.5;
};
```

| Option | Default | Description |
|---|---|---|
| `sandboxSettings` | `null` | `null` = unmanaged. An attribute set (even `{ }`) = managed: the game's defaults merged with your keys are rendered into a complete file in the Nix store and mounted read-only. Values: bool (`True`/`False`), int, float, or a one-line string. Unknown keys give an evaluation warning (catches typos) and are still passed on. |
| `sandboxSettingsFile` | `null` | A complete hand-written `SandboxSettings.ini` instead. A Nix path (`./SandboxSettings.ini`) is copied to the store; a string path (`"/etc/abiotic-factor/SandboxSettings.ini"`) is mounted in place and must be readable by UID 10000. |

Set only one of the two, and do not also pass `-SandboxIniPath=` in
`extraArgs` / `AF_EXTRA_ARGS` (both are rejected). Changing
`sandboxSettings` changes the container definition, so
`nixos-rebuild switch` **restarts the server** (unsaved progress is lost,
see [Stopping and saving](#stopping-and-saving)). With a string
`sandboxSettingsFile`, edits take effect at the next
`systemctl restart podman-abiotic-factor`.

### Mods

The game's official mods come from [mod.io](https://mod.io/g/abiotic-factor).
List them by **numeric ID**: the number on each mod's mod.io page, not
its name.

```sh
AF_MODS=6472275;6472552
AF_MODIO_TOKEN=eyJ...          # optional, recommended; a secret
```

How the server handled them in testing (game 1.5 under Wine; later game
versions may behave differently):

- **Every start downloaded every listed mod again**, so each restart gets
  the newest version of each mod. We found no way to pin mod versions. A few
  small mods take seconds; large ones are limited by your connection.
- **Token.** With `AF_MODIO_TOKEN`, the server also downloads the mods
  your mods depend on. Without it, list those yourself (the launcher warns
  you). Create the token at [mod.io/me/access](https://mod.io/me/access)
  (an OAuth 2 access token; the **read** scope was enough in testing). It is tied to that
  mod.io account and expires after a year. Use a separate mod.io account
  for the server, and put the token where the passwords go: `.env`, an
  `--env-file`, or the NixOS `environmentFile`, never a Nix option.
- **Players** see the server's mods when they join and are offered to
  install them in one click.
- **A mod that fails** (wrong ID, removed from mod.io, not yet updated for
  a new game version) makes the server refuse to start. The launcher
  stops the container at once with an error that explains this, instead
  of the game's 5-minute wait. `AF_MODS_OVERRIDE_WARNINGS=true` starts
  with the mods that did load.
- **Mods change the world.** Adding a mod writes its content into the
  world; removing one deletes it again, and the developers don't
  guarantee stability. So before the first start with a different mod
  list (added, removed, or all removed), the launcher copies the world to
  `/data/backups/mod-changes/<world>/<time>/` with a `MODS.txt` that names
  the old and new list. It keeps the newest 5. Turn this off with
  `AF_MODS_BACKUP=false`.
- **Game updates** can disable mods until their authors update them; see
  [the runbook](docs/RUNBOOK.md#mods).

NixOS:

```nix
services.abiotic-factor = {
  mods = [ 6472275 6472552 ];
  environmentFile = "/run/secrets/abiotic-factor.env";  # AF_MODIO_TOKEN=...
};
```

Changing `mods` restarts the server on `nixos-rebuild switch`. Passing mod
flags (`-Mods=`, `-ModioToken=`, …) in `AF_EXTRA_ARGS` / `extraArgs` is
rejected while the mod settings are used; `-ModioToken=` is always
rejected there, because it would be logged unmasked.

## Data layout

Everything writable is in the `/data` volume:

| Path | Contents |
|---|---|
| `/data/server/` | Server files from Steam (re-downloadable) |
| `/data/server/AbioticFactor/Saved/` | **Your worlds, configs and logs: back this up** |
| `/data/wine/` | Wine prefix (re-created if deleted); mods are downloaded into it (`drive_c/modio/`) |
| `/data/backups/mod-changes/` | World copies taken when the mod list changed |
| `/data/.af-mods/` | The mod list last started with, per world |

## Stopping and saving

We found no way to shut the server down gracefully under Wine: none of
the signals we tried made it save first (details in [HARDENING.md](docs/HARDENING.md#graceful-stop)).
It autosaves on its own (community reports: every 30 minutes, with rotating
copies in `Saved/SaveGames/Server/Backups/`) and checks the world save for
corruption on start. Anything since the last autosave is lost on stop, so
stop it when nobody is playing, ideally shortly after an autosave.
`docker stop` usually returns within a few seconds.

## Troubleshooting

### Not in the server browser?

1. **Wait** a minute after `Session creation completed`, then search the
   in-game browser by name (check the filters, e.g. password-protected
   servers).
2. **Ports**: both 7777/udp **and** 27015/udp must be published with the
   same number on both sides (`-p 7777:7777/udp`), and both must be UDP.
   If you change `AF_GAME_PORT`/`AF_QUERY_PORT`, change the `-p` mappings too.
3. **Host firewall**: open both UDP ports (`ufw allow 7777/udp` etc., or
   `openFirewall = true` on NixOS).
4. **Home router / NAT**: forward both UDP ports to the host's LAN IP. If your
   ISP uses CGNAT (your router's WAN IP differs from what
   whatismyip shows), port forwarding usually won't work; use a VPS or a tunnel.
5. **Cloud firewall**: VPS providers (AWS security groups, Hetzner, Oracle,
   GCP, …) have a separate firewall in their web console. Allow inbound UDP
   7777 and 27015 there as well.
6. **Several servers on one host**: give each its own pair of ports.

### Volume permission errors

The container runs as UID 10000 and does not change file ownership itself. If
`/data` is not writable it stops with exit code 3 and prints the fix. In
short:

- **Named volume** (`-v abiotic-data:/data`, as in the quick start): should
  work without extra steps.
- **Bind mount, rootful Docker**: `sudo chown -R 10000:10000 /srv/abiotic`
- **Bind mount, rootless Podman**: `podman unshare chown -R 10000:10000 /srv/abiotic`,
  or keep your own ownership and run with
  `--userns=keep-id:uid=10000,gid=10000`.
- **Bind mount, no sudo / rootless Docker**:
  `docker run --rm --user 0 -v /srv/abiotic:/data debian:stable-slim chown -R 10000:10000 /data`

### Other

- **`DepotDownloader failed`**: check outbound internet access and free disk
  space; retry, or set `AF_VALIDATE_FILES=true` once.
- **Container restarts with exit 2**: invalid configuration; the log says
  which variable.
- **`the server refused to start because a mod ...`**: see
  [Mods](#mods) and the [runbook](docs/RUNBOOK.md#mods).
- **Health status `unhealthy`**: the server is not answering Steam queries on
  `AF_QUERY_PORT`. Check the log for a crash.

## Security notes

- Passwords and the mod.io token are plain environment variables (from
  `.env` or `environmentFile`). Anyone who can run `docker inspect` on the
  container can read them, as with any env var.
- The game only accepts them as command-line flags, so they are also
  visible in the host's process list (`ps`) to other users on the host,
  and the game writes its command line into
  `Saved/Logs/AbioticFactor.log` in your volume. On shared hosts, mount
  `/proc` with `hidepid=invisible`. Forwarded container logs are masked.

## Contributing

Only Docker is needed: see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE) for this repository. The game server you download is subject
to Steam's and the developers' terms.
