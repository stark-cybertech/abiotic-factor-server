# Contributing

**All you need is Docker** (or Podman). You never need Nix unless you touch
`nix/`, `flake.nix` or `flake.lock`.

## Layout

| Path | What |
|---|---|
| `Dockerfile`, `launcher.sh` | The product |
| `compose.yaml`, `.env.example` | Reference hardened deployment |
| `SandboxSettings.ini.example` | All sandbox keys with the game's defaults (for `AF_SANDBOX_INI`) |
| `tests/smoke.sh` | Smoke test (CI and local) |
| `docs/HARDENING.md` | Every hardening decision and why. Update it with any change to flags. |
| `nix/`, `flake.*` | Optional NixOS module (maintainer-owned) |
| `nix/sandbox-defaults.nix` | The same defaults for `sandboxSettings`; `nix flake check` fails if it drifts from the example |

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
- When the game adds or changes a sandbox setting, update
  `SandboxSettings.ini.example` and `nix/sandbox-defaults.nix` together
  (from the [official sample](https://github.com/DFJacob/AbioticFactorDedicatedServer/blob/main/SandboxSettings.ini)).
- Game files must never end up in an image layer (CI checks it).
- Nothing may need root at runtime. If a change seems to need a capability,
  a writable root filesystem or a root entrypoint, open an issue first.
- The launcher must never print a password. Run new output through `mask`.
- Commit messages: imperative, explain *why*.

## Releasing (maintainers)

Images are built and pushed **only by CI**, from a `vX.Y.Z` tag
(`.github/workflows/image.yml`, job `push`). That way every published image
has passed lint and the smoke test, and carries provenance and an SBOM.
No registry credentials are stored: the job logs in with the workflow's own
`GITHUB_TOKEN` (`packages: write`).

| Event | What CI does |
|---|---|
| Pull request, push to `main` | lint, build, smoke test. Nothing is pushed. |
| Tag `vX.Y.Z` | the same, then build and push `X.Y.Z`, `X.Y`, `X` and `latest` |

### One-time setup

1. Create the repository `stark-cybertech/abiotic-factor-server` on GitHub,
   then add it as a remote and push `main`:
   ```sh
   git remote add origin git@github.com:stark-cybertech/abiotic-factor-server.git
   git push -u origin main
   ```
2. **Actions**: check that the `image` workflow ran green on `main`. This is
   its first real run with Docker; nothing is published yet.
3. **Org settings** (Settings → Actions → General): Actions allowed, and
   workflows may request `packages: write`. (The job requests it
   explicitly, so the default read-only token setting is fine.)
4. Install the Renovate GitHub app on the repository (optional, for the
   automatic updates).

### Each release

```sh
git tag -a v0.1.0 -m "v0.1.0"
git push origin v0.1.0
```

Watch the `image` workflow; the `push` job runs after `build-test`
passes. Then:

- **First release only:** in the org's *Packages* →
  `abiotic-factor-server` → *Package settings*, check that the repository
  is linked (via the `org.opencontainers.image.source` label) and set the
  visibility to **Public**. New GHCR packages can start out private, and
  the README's anonymous `docker pull` only works on a public package.
- Check that it pulls without logging in:
  ```sh
  docker logout ghcr.io
  docker pull ghcr.io/stark-cybertech/abiotic-factor-server:0.1.0
  docker inspect --format '{{ index .Config.Labels "org.opencontainers.image.version" }}' \
    ghcr.io/stark-cybertech/abiotic-factor-server:0.1.0     # -> 0.1.0
  ```
- The NixOS module's `defaultImage` names a tag (currently `0.1.0`), and
  that tag only exists after this release. For later releases, Renovate
  opens a PR to bump it; merge it so flake users get the new image.

Use [semver](https://semver.org): patch for image or base updates, minor
for new `AF_*` variables, major for anything that breaks existing
deployments (a renamed variable, a changed UID, a new data layout).

### Manual push (emergency only)

If CI is unavailable, a maintainer can push from a workstation. This needs a
**classic** personal access token with `write:packages`; GHCR does not
accept fine-grained tokens. A manual push has no provenance or SBOM, so
run the smoke test first:

```sh
v=0.1.1
docker build --build-arg VERSION=$v -t ghcr.io/stark-cybertech/abiotic-factor-server:$v .
tests/smoke.sh ghcr.io/stark-cybertech/abiotic-factor-server:$v
echo "$GHCR_TOKEN" | docker login ghcr.io -u <github-user> --password-stdin
docker push ghcr.io/stark-cybertech/abiotic-factor-server:$v
```

With Podman, build with `--format docker`, or the `HEALTHCHECK` is lost.
Tag the commit `v$v` afterwards, so the release and the image match.
