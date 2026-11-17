# syntax=docker/dockerfile:1
#
# Abiotic Factor dedicated server (Steam app 2857200) on Linux via Wine.
#
# This image contains NO game files. The server is downloaded from Steam
# (anonymous login, DepotDownloader) into /data on first start.
# See docs/HARDENING.md for the reasoning behind every directive here.

# Base image, pinned by digest. Renovate bumps the digest (renovate.json).
ARG DEBIAN_IMAGE=debian:stable-slim@sha256:cd9f2189b62dc5ce003b22ad8cb109bbc3cef8ddcc8bc13771472a6edeb16980

# DepotDownloader release, pinned, and the SHA-256 of its linux-x64 zip.
# Both must change together (Renovate bumps the version; see CONTRIBUTING.md).
# renovate: datasource=github-releases depName=SteamRE/DepotDownloader extractVersion=^DepotDownloader_(?<version>.+)$
ARG DEPOTDOWNLOADER_VERSION=3.4.0
# SHA-256 of DepotDownloader-linux-x64.zip for the version above.
# Must be updated together with the version (see CONTRIBUTING.md).
ARG DEPOTDOWNLOADER_SHA256=a999dec66b4850fc961bd50366696d23c2d0fad7b18790e6a5647b2f19097a53

###############################################################################
# Stage 1: fetch and verify DepotDownloader. Nothing from this stage except
# the verified binary reaches the final image (no curl/unzip there).
###############################################################################
FROM ${DEBIAN_IMAGE} AS fetch

ARG DEPOTDOWNLOADER_VERSION
ARG DEPOTDOWNLOADER_SHA256

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

# Build-stage tools only; versions are not pinned because this stage is
# discarded and its output is verified by checksum.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl unzip \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /fetch
RUN curl -fsSL --proto '=https' --tlsv1.2 -o dd.zip \
      "https://github.com/SteamRE/DepotDownloader/releases/download/DepotDownloader_${DEPOTDOWNLOADER_VERSION}/DepotDownloader-linux-x64.zip" \
 && echo "${DEPOTDOWNLOADER_SHA256}  dd.zip" | sha256sum -c - \
 && unzip -q dd.zip DepotDownloader LICENSE \
 && chmod 0755 DepotDownloader

###############################################################################
# Stage 2: runtime.
###############################################################################
FROM ${DEBIAN_IMAGE}

ARG VERSION=dev
ARG DEPOTDOWNLOADER_VERSION

LABEL org.opencontainers.image.title="abiotic-factor-server" \
      org.opencontainers.image.description="Non-root, read-only-rootfs friendly Abiotic Factor dedicated server (Wine). Contains no game files; the server is downloaded from Steam on first start." \
      org.opencontainers.image.source="https://github.com/stark-cybertech/abiotic-factor-server" \
      org.opencontainers.image.url="https://github.com/stark-cybertech/abiotic-factor-server" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.licenses="MIT"

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

# Debian's own Wine (64-bit only: the server is a Win64 binary, so no i386
# multiarch). tini is PID 1. ca-certificates for DepotDownloader's TLS.
# Package versions follow the digest-pinned base image; Renovate bumps that.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      tini \
      wine \
      wine64 \
 && rm -rf /var/lib/apt/lists/* /var/cache/apt/* /var/log/* \
 # Strip every setuid/setgid bit: nothing in this image needs privilege.
 && find / -xdev -type f -perm /6000 -exec chmod a-s {} + \
 # Fixed non-root user. No login shell, home is the data volume.
 && groupadd --system --gid 10000 abiotic \
 && useradd --system --uid 10000 --gid 10000 --home-dir /data --no-create-home \
      --shell /usr/sbin/nologin abiotic \
 && install -d -m 0750 -o 10000 -g 10000 /data

COPY --from=fetch /fetch/DepotDownloader /usr/local/bin/DepotDownloader
COPY --from=fetch /fetch/LICENSE /usr/share/doc/depotdownloader/LICENSE
COPY --chmod=0755 launcher.sh /usr/local/bin/launcher.sh

ENV HOME=/data \
    WINEPREFIX=/data/wine \
    WINEARCH=win64 \
    WINEDEBUG=-all \
    # No Mono/Gecko install prompts, no GUI.
    WINEDLLOVERRIDES="mscoree,mshtml=" \
    # DepotDownloader is a .NET single-file app: avoid the libicu dependency.
    DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DEPOTDOWNLOADER_VERSION=${DEPOTDOWNLOADER_VERSION}

USER 10000:10000
WORKDIR /data
VOLUME ["/data"]

# 7777/udp game, 27015/udp Steam query.
EXPOSE 7777/udp 27015/udp

# No STOPSIGNAL override: tested, neither SIGTERM nor SIGINT (with or without
# -log or a TTY) makes the server save under Wine; both end it within ~3 s.
# See docs/HARDENING.md, "Graceful stop".

# Healthcheck: while the launcher is still downloading or creating the Wine
# prefix it reports healthy if it is alive (the first download can take far
# longer than any sane start period). Once the server runs, it must answer
# a Steam A2S_INFO query on the query port. The query is sent with bash's
# /dev/udp, so no extra tools are needed in the image.
HEALTHCHECK --interval=30s --timeout=10s --start-period=5m --retries=3 \
  CMD ["/usr/local/bin/launcher.sh", "healthcheck"]

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/launcher.sh"]
