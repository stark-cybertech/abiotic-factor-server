# Contributing

**All you need is Docker** (or Podman). You never need Nix unless you touch
`nix/`, `flake.nix` or `flake.lock`.

## Layout

| Path | What |
|---|---|
| `Dockerfile`, `launcher.sh` | The product |
| `compose.yaml`, `.env.example` | Reference hardened deployment |
| `tests/smoke.sh` | Smoke test (CI and local) |
| `docs/HARDENING.md` | Every hardening decision and why. Update it with any change to flags. |
| `nix/`, `flake.*` | Optional NixOS module (maintainer-owned) |

## Build

```sh
docker build -t abiotic-factor-server:dev .
```

Podman: add `--format docker`, otherwise the OCI format silently drops the
`HEALTHCHECK` (the smoke test catches this):

```sh
podman build --format docker -t abiotic-factor-server:dev .
```

## Lint

The same pinned versions as CI:

```sh
docker run --rm -i hadolint/hadolint:v2.15.1 < Dockerfile
docker run --rm -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:v0.11.0 -x launcher.sh tests/smoke.sh
docker compose -f compose.yaml config --quiet
```

## Smoke test

No game download, no published ports, about a minute:

```sh
tests/smoke.sh abiotic-factor-server:dev
# with Podman (also tests --userns=keep-id):
CONTAINER_ENGINE=podman tests/smoke.sh localhost/abiotic-factor-server:dev
```

It runs the image with every hardening flag and checks the UID, read-only
root, capabilities, `no_new_privs`, setuid bits, image size (< 1.5 GiB),
that no game files are in any layer, environment validation, the `/data`
permission errors, password masking and Wine prefix creation.

## A real run (optional, local only)

Downloads about 3.3 GB once; reuse the directory between runs. This publishes
UDP ports on your machine; drop the `-p` lines to keep them inside the
container.

```sh
mkdir -p /tmp/af-data
# rootless Podman: map your user to UID 10000 for the bind mount
podman run --rm -it --name af-dev \
  --read-only --tmpfs /tmp --cap-drop=ALL --security-opt=no-new-privileges \
  --user 10000:10000 --userns=keep-id:uid=10000,gid=10000 \
  -v /tmp/af-data:/data -p 7777:7777/udp -p 27015:27015/udp \
  -e AF_SERVER_NAME=dev-test -e AF_SERVER_PASSWORD=dev \
  localhost/abiotic-factor-server:dev
```

With rootful Docker, `sudo chown -R 10000:10000 /tmp/af-data` first and drop
the `--userns` flag. It is up when the log shows `Session creation
completed`; `podman healthcheck run af-dev` should then succeed.

## Bumping DepotDownloader

Renovate opens a PR that bumps `DEPOTDOWNLOADER_VERSION`. The build then
**fails on purpose** until the checksum is updated in the same PR:

```sh
v=3.4.0   # the new version
curl -fsSL "https://github.com/SteamRE/DepotDownloader/releases/download/DepotDownloader_${v}/DepotDownloader-linux-x64.zip" | sha256sum
```

Put the result in `DEPOTDOWNLOADER_SHA256` in the `Dockerfile`.

## Rules of thumb

- `AF_*` variables are public API: never rename one; add new ones to the
  README table, `.env.example`, `compose.yaml` and `nix/module.nix` (1:1).
- Game files must never end up in an image layer (CI checks it).
- Nothing may need root at runtime. If a change seems to need a capability,
  a writable root filesystem or a root entrypoint, open an issue first.
- The launcher must never print a password. Run new output through `mask`.
- Commit messages: imperative, explain *why*.

## Releasing (maintainers)

Push a `vX.Y.Z` tag. CI pushes `X.Y.Z`, `X.Y`, `X` and `latest` to GHCR.
Renovate then bumps the NixOS module's default image tag.
