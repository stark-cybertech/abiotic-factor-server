# NixOS module: runs the published OCI image (the same runtime as Docker
# users) through virtualisation.oci-containers, with the same hardening as
# compose.yaml. It deliberately does not build its own Wine stack.
#
# Passwords are NOT options: anything set as a Nix option ends up in the
# world-readable Nix store. Put AF_SERVER_PASSWORD / AF_ADMIN_PASSWORD in
# `environmentFile` instead (agenix / sops-nix secret paths work as-is).
{ config, lib, ... }:

let
  cfg = config.services.abiotic-factor;
  inherit (lib) mkOption mkEnableOption mkIf types;

  # Bump together with the release tag (Renovate does this).
  defaultImage = "ghcr.io/stark-cybertech/abiotic-factor-server:0.1.0";

  boolStr = b: if b then "true" else "false";
in
{
  options.services.abiotic-factor = {
    enable = mkEnableOption "the Abiotic Factor dedicated server (OCI container)";

    image = mkOption {
      type = types.str;
      default = defaultImage;
      example = "ghcr.io/stark-cybertech/abiotic-factor-server:latest";
      description = "OCI image to run. Defaults to the pinned release of this flake.";
    };

    serverName = mkOption {
      type = types.strMatching ''[^"]{1,63}'';
      default = "Abiotic Factor Server";
      description = "Name in the server browser. Maps to AF_SERVER_NAME.";
    };

    maxPlayers = mkOption {
      type = types.ints.between 1 24;
      default = 6;
      description = "Maximum players (more than 6 is not recommended). Maps to AF_MAX_PLAYERS.";
    };

    ports = {
      game = mkOption {
        type = types.port;
        default = 7777;
        description = "Game port (UDP), published 1:1 on the host. Maps to AF_GAME_PORT.";
      };
      query = mkOption {
        type = types.port;
        default = 27015;
        description = "Steam query port (UDP), published 1:1 on the host. Maps to AF_QUERY_PORT.";
      };
    };

    worldSaveName = mkOption {
      type = types.strMatching "[A-Za-z0-9_-]{1,64}";
      default = "Cascade";
      description = "World save folder. Maps to AF_WORLD_SAVE_NAME.";
    };

    autoUpdate = mkOption {
      type = types.bool;
      default = true;
      description = "Update the server from Steam on every start. Maps to AF_AUTO_UPDATE.";
    };

    validateFiles = mkOption {
      type = types.bool;
      default = false;
      description = "Checksum all game files on update (slow). Maps to AF_VALIDATE_FILES.";
    };

    extraArgs = mkOption {
      type = types.listOf (types.strMatching "[^[:space:]]+");
      default = [ ];
      example = [ "-PlatformLimited=PC" ];
      description = "Extra server flags. Maps to AF_EXTRA_ARGS (joined with spaces).";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open the game and query UDP ports in the NixOS firewall.";
    };

    environmentFile = mkOption {
      type = types.nullOr (types.strMatching "/.+");
      default = null;
      example = "/run/agenix/abiotic-factor.env";
      description = ''
        Path (a string, so it is never copied into the Nix store) to a file
        with KEY=value lines, read by podman when the container starts.
        Use it for AF_SERVER_PASSWORD and AF_ADMIN_PASSWORD.
      '';
    };

    dataDir = mkOption {
      type = types.str;
      default = "/var/lib/abiotic-factor";
      description = "Host directory mounted at /data (game files, Wine prefix, saves). Created 10000:10000.";
    };

    extraEnvironment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Additional environment variables for the container. Never put passwords here.";
    };

    memoryMax = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "8g";
      description = "Container memory limit (podman --memory syntax), or null for none.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.ports.game != cfg.ports.query;
        message = "services.abiotic-factor.ports.game and ports.query must differ.";
      }
      {
        assertion = !(cfg.extraEnvironment ? AF_SERVER_PASSWORD || cfg.extraEnvironment ? AF_ADMIN_PASSWORD);
        message = "services.abiotic-factor: do not put passwords in extraEnvironment (it lands in the Nix store); use environmentFile.";
      }
    ];

    systemd.tmpfiles.settings."10-abiotic-factor".${cfg.dataDir}.d = {
      user = "10000";
      group = "10000";
      mode = "0750";
    };

    virtualisation.oci-containers.containers.abiotic-factor = {
      inherit (cfg) image;
      # Same flags as compose.yaml. The image already sets USER 10000:10000;
      # it is repeated so the guarantee does not depend on the image.
      user = "10000:10000";
      environment = {
        AF_SERVER_NAME = cfg.serverName;
        AF_MAX_PLAYERS = toString cfg.maxPlayers;
        AF_GAME_PORT = toString cfg.ports.game;
        AF_QUERY_PORT = toString cfg.ports.query;
        AF_WORLD_SAVE_NAME = cfg.worldSaveName;
        AF_AUTO_UPDATE = boolStr cfg.autoUpdate;
        AF_VALIDATE_FILES = boolStr cfg.validateFiles;
        AF_EXTRA_ARGS = lib.concatStringsSep " " cfg.extraArgs;
      } // cfg.extraEnvironment;
      environmentFiles = lib.optional (cfg.environmentFile != null) cfg.environmentFile;
      ports = [
        "${toString cfg.ports.game}:${toString cfg.ports.game}/udp"
        "${toString cfg.ports.query}:${toString cfg.ports.query}/udp"
      ];
      volumes = [ "${cfg.dataDir}:/data" ];
      extraOptions = [
        "--read-only"
        "--tmpfs=/tmp"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        "--stop-signal=SIGINT"
        "--stop-timeout=120"
      ] ++ lib.optional (cfg.memoryMax != null) "--memory=${cfg.memoryMax}";
    };

    # oci-containers defaults TimeoutStopSec to 120 s, the same as our podman
    # --stop-timeout, so systemd could kill podman while the server is still
    # saving. Give podman 30 s of headroom. Priority 90 beats the module's plain
    # assignment; users can still use lib.mkForce.
    systemd.services."${config.virtualisation.oci-containers.backend}-abiotic-factor".serviceConfig.TimeoutStopSec =
      lib.mkOverride 90 150;

    networking.firewall.allowedUDPPorts = mkIf cfg.openFirewall [ cfg.ports.game cfg.ports.query ];
  };
}
