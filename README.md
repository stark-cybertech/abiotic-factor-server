# Abiotic Factor dedicated server (hardened container)

> **Legal note:** this image contains **no game files**. The Abiotic Factor
> dedicated server (Steam app 2857200) is downloaded from Steam, anonymously,
> into your data volume on first start. Abiotic Factor is © Deep Field Games /
> Playstack; this project is not affiliated with them.

Runs the Windows-only dedicated server on Linux through Wine, as a container
that:

- runs as a fixed non-root user (UID/GID 10000), never as root, with no
  setuid binaries in the image;
- works with a read-only root filesystem, all capabilities dropped and
  `no-new-privileges`, and with rootless Podman;
- is actively maintained (base image, Wine and DepotDownloader are tracked
  by Renovate and tested in CI).

**Why non-root?** Existing images run a large, closed-source Windows
binary plus Wine as root, so any exploit in the game's network code would
start with root in the container, one kernel bug away from the host. Here
a compromise gets an unprivileged user that can write only its own data
directory. None of this costs you anything: the server needs no privileges
at all.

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
```

Files decrypted by agenix or sops-nix work as-is, e.g.
`environmentFile = config.age.secrets.abiotic-factor.path;`.

The data directory (`/var/lib/abiotic-factor` by default) is created with
owner 10000:10000 by systemd-tmpfiles. The unit is
`podman-abiotic-factor.service`; logs are in `journalctl -u podman-abiotic-factor`.

## Configuration

All configuration is through environment variables. This table is the
public API; names are stable.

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
| `AF_DRY_RUN` | `false` | via `extraEnvironment` | Do everything except start the server, then exit. For testing. |

NixOS-only options: `enable`, `image` (default: this flake's pinned release
tag), `openFirewall` (default `false`), `environmentFile`, `dataDir`,
`extraEnvironment`, `memoryMax` (Podman `--memory`, e.g. `"8g"`).

Invalid values stop the container at start with a message listing every
problem. Passwords are never printed: the launcher masks them in its own
output **and** in the server log it forwards (the game logs its own
command line).

Sandbox settings (difficulty, loot respawn, …) live in
`/data/server/AbioticFactor/Saved/SaveGames/Server/Worlds/<world>/SandboxSettings.ini`,
see the [official list](https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Technical-%E2%80%90-Sandbox-Options).
Admins without a password go in `.../SaveGames/Server/Admin.ini`.

## Data layout

Everything writable is in the `/data` volume:

| Path | Contents |
|---|---|
| `/data/server/` | Server files from Steam (re-downloadable) |
| `/data/server/AbioticFactor/Saved/` | **Your worlds, configs and logs: back this up** |
| `/data/wine/` | Wine prefix (re-created if deleted) |

## Stopping and saving

The server **cannot be shut down gracefully** under Wine: no signal makes
it save first (tested; see [HARDENING.md](docs/HARDENING.md#graceful-stop)).
It autosaves on its own (community reports: every 30 minutes, with rotating
copies in `Saved/SaveGames/Server/Backups/`) and checks the world save for
corruption on start. Anything since the last autosave is lost on stop, so
stop it when nobody is playing, ideally shortly after an autosave.
`docker stop` returns within a few seconds.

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
   whatismyip shows), port forwarding cannot work; use a VPS or a tunnel.
5. **Cloud firewall**: VPS providers (AWS security groups, Hetzner, Oracle,
   GCP, …) have a separate firewall in their web console. Allow inbound UDP
   7777 and 27015 there as well.
6. **Several servers on one host**: give each its own pair of ports.

### Volume permission errors

The container runs as UID 10000 and never changes ownership itself. If
`/data` is not writable it stops with exit code 3 and prints the fix. In
short:

- **Named volume** (`-v abiotic-data:/data`, as in the quick start): works
  out of the box.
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
- **Health status `unhealthy`**: the server is not answering Steam queries on
  `AF_QUERY_PORT`. Check the log for a crash.

## Security notes

- Passwords are plain environment variables (from `.env` or
  `environmentFile`). Anyone who can run `docker inspect` on the container
  can read them, as with any env var.
- The game only accepts passwords as command-line flags, so they are also
  visible in the host's process list (`ps`) to other users on the host,
  and the game writes its command line into
  `Saved/Logs/AbioticFactor.log` in your volume. On shared hosts, mount
  `/proc` with `hidepid=invisible`. Forwarded container logs are masked.

## Contributing

Only Docker is needed: see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE) for this repository. The game server you download is subject
to Steam's and the developers' terms.
