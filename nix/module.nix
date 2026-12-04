# NixOS module: runs the published OCI image (the same runtime as Docker
# users) through virtualisation.oci-containers, with the same hardening as
# compose.yaml. It deliberately does not build its own Wine stack.
#
# Passwords are NOT options: anything set as a Nix option ends up in the
# world-readable Nix store. Put AF_SERVER_PASSWORD / AF_ADMIN_PASSWORD in
# `environmentFile` instead (agenix / sops-nix secret paths work as-is).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.abiotic-factor;
  inherit (lib)
    mkOption
    mkEnableOption
    mkIf
    types
    ;

  # Bump together with the release tag (Renovate does this).
  defaultImage = "ghcr.io/stark-cybertech/abiotic-factor-server:0.3.0";

  boolStr = b: if b then "true" else "false";

  # --- sandbox settings ------------------------------------------------------
  # Every key the game documents, with its default (nix/sandbox-defaults.nix).
  sandboxDefaults = import ./sandbox-defaults.nix;
  sandboxMount = "/config/SandboxSettings.ini";

  sandboxValue =
    v:
    if builtins.isBool v then
      (if v then "True" else "False")
    # toJSON prints 1.5 as "1.5" (toString would print "1.500000").
    else if builtins.isFloat v then
      builtins.toJSON v
    else
      toString v;

  # A complete file: defaults merged with the user's keys, so the result does
  # not depend on how the server treats missing keys.
  sandboxText =
    if cfg.sandboxSettings == null then
      null
    else
      "[SandboxSettings]\n"
      + lib.concatStrings (
        lib.mapAttrsToList (k: v: "${k}=${sandboxValue v}\n") (sandboxDefaults // cfg.sandboxSettings)
      );

  sandboxFile =
    if cfg.sandboxSettingsFile != null then
      cfg.sandboxSettingsFile
    else if sandboxText != null then
      pkgs.writeText "SandboxSettings.ini" sandboxText
    else
      null;

  sandboxKeys = lib.attrNames (if cfg.sandboxSettings == null then { } else cfg.sandboxSettings);
  unknownSandboxKeys = lib.filter (k: !(sandboxDefaults ? ${k})) sandboxKeys;
  badSandboxKeys = lib.filter (k: builtins.match "[A-Za-z][A-Za-z0-9_]*" k == null) sandboxKeys;

  # --- mods ------------------------------------------------------------------
  duplicateMods = lib.unique (lib.filter (m: lib.count (x: x == m) cfg.mods > 1) cfg.mods);
  hasArg = prefix: lib.any (a: lib.hasPrefix prefix (lib.toLower a)) cfg.extraArgs;
  modArgs = [
    "-mods="
    "-modsdir="
    "-modinstalltimeout="
    "-overridemodwarnings"
  ];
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

    sandboxSettings = mkOption {
      type = types.nullOr (
        types.attrsOf (
          types.oneOf [
            types.bool
            types.int
            types.float
            (types.strMatching "[^\n\r]*")
          ]
        )
      );
      default = null;
      example = {
        GameDifficulty = 2;
        LootRespawnEnabled = true;
        EnemySpawnRate = 1.5;
        DayNightCycleSpeedMultiplier = 0.5;
      };
      description = ''
        World sandbox settings (SandboxSettings.ini), see
        https://github.com/DFJacob/AbioticFactorDedicatedServer/wiki/Technical-%E2%80%90-Sandbox-Options
        for every key. `null` (the default) leaves the per-world file in the
        save folder alone. An attribute set (even `{ }`) makes the file
        managed: the game's defaults merged with these keys are rendered into
        the Nix store, mounted read-only and installed by the launcher on
        every start (AF_SANDBOX_INI), so changes made in-game are replaced.
        Booleans are written True/False. Unknown keys produce a warning.
        Changing this restarts the server on the next `nixos-rebuild switch`.
      '';
    };

    sandboxSettingsFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = "/etc/abiotic-factor/SandboxSettings.ini";
      description = ''
        A complete SandboxSettings.ini to use instead of `sandboxSettings`.
        It is mounted read-only and must be readable by UID 10000. A Nix
        path literal (`./SandboxSettings.ini`) is copied into the store; a
        string path is used in place. Changing its contents takes effect on
        the next restart of the service.
      '';
    };

    # Read-only view of the rendered file, for nix/tests/eval.nix.
    internal.sandboxIniText = mkOption {
      type = types.nullOr types.str;
      default = sandboxText;
      defaultText = lib.literalMD "rendered from `sandboxSettings`";
      internal = true;
      readOnly = true;
      description = "Rendered SandboxSettings.ini from sandboxSettings (null when not used).";
    };

    mods = mkOption {
      type = types.listOf types.ints.positive;
      default = [ ];
      example = [
        6472275
        6472552
      ];
      description = ''
        mod.io mod IDs (the number on each mod's mod.io page). Maps to
        AF_MODS. The server downloads them on every start, so each restart
        gets the newest version. Players are offered the server's mods when
        they join. Put a mod.io token (AF_MODIO_TOKEN) in `environmentFile`
        so that the mods these depend on are downloaded too. Changing this
        restarts the server on the next `nixos-rebuild switch`.
      '';
    };

    modsBackup = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Copy the world to `dataDir`/backups/mod-changes/ before the first
        start with a different mod list (the newest 5 are kept). Maps to
        AF_MODS_BACKUP.
      '';
    };

    modInstallTimeout = mkOption {
      type = types.nullOr (types.ints.between 60 7200);
      default = null;
      description = "Seconds the server waits for mod downloads (null: the server's default, 900). Maps to AF_MOD_INSTALL_TIMEOUT.";
    };

    overrideModWarnings = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Start even if some mods failed to install or load, with the ones
        that did. Maps to AF_MODS_OVERRIDE_WARNINGS.
      '';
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
        Use it for AF_SERVER_PASSWORD, AF_ADMIN_PASSWORD and AF_MODIO_TOKEN.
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
        assertion =
          !(cfg.extraEnvironment ? AF_SERVER_PASSWORD || cfg.extraEnvironment ? AF_ADMIN_PASSWORD);
        message = "services.abiotic-factor: do not put passwords in extraEnvironment (it lands in the Nix store); use environmentFile.";
      }
      {
        assertion = cfg.sandboxSettings == null || cfg.sandboxSettingsFile == null;
        message = "services.abiotic-factor: set sandboxSettings or sandboxSettingsFile, not both.";
      }
      {
        assertion =
          sandboxFile == null
          || !(lib.any (a: lib.hasPrefix "-sandboxinipath=" (lib.toLower a)) cfg.extraArgs);
        message = "services.abiotic-factor: remove -SandboxIniPath= from extraArgs; sandboxSettings/sandboxSettingsFile set it.";
      }
      {
        assertion = duplicateMods == [ ];
        message = "services.abiotic-factor.mods: duplicate mod ID(s) ${
          lib.concatMapStringsSep ", " toString duplicateMods
        }.";
      }
      {
        assertion = !(cfg.extraEnvironment ? AF_MODIO_TOKEN);
        message = "services.abiotic-factor: do not put AF_MODIO_TOKEN in extraEnvironment (it lands in the Nix store); use environmentFile.";
      }
      {
        assertion = !(hasArg "-modiotoken=");
        message = "services.abiotic-factor: remove -ModioToken= from extraArgs (it would be stored and logged in clear); put AF_MODIO_TOKEN in environmentFile.";
      }
      {
        assertion = cfg.mods == [ ] || !(lib.any hasArg modArgs);
        message = "services.abiotic-factor: remove -Mods=, -ModsDir=, -ModInstallTimeout= and -OverrideModWarnings from extraArgs; the mods options set them.";
      }
      {
        assertion = badSandboxKeys == [ ];
        message = "services.abiotic-factor.sandboxSettings: invalid key(s) ${lib.concatStringsSep ", " badSandboxKeys} (letters, digits and '_', starting with a letter).";
      }
    ];

    warnings = map (
      k:
      "services.abiotic-factor.sandboxSettings: '${k}' is not a known sandbox setting (typo?). It is passed to the server anyway."
    ) unknownSandboxKeys;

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
      }
      // lib.optionalAttrs (sandboxFile != null) {
        AF_SANDBOX_INI = sandboxMount;
      }
      # Only non-defaults, so a config without mods has the same environment
      # as before. AF_MODS_BACKUP must still reach the launcher when mods = [ ]:
      # removing every mod is a change it backs up.
      // lib.optionalAttrs (cfg.mods != [ ]) {
        AF_MODS = lib.concatMapStringsSep ";" toString cfg.mods;
      }
      // lib.optionalAttrs (!cfg.modsBackup) {
        AF_MODS_BACKUP = "false";
      }
      // lib.optionalAttrs (cfg.modInstallTimeout != null) {
        AF_MOD_INSTALL_TIMEOUT = toString cfg.modInstallTimeout;
      }
      // lib.optionalAttrs cfg.overrideModWarnings {
        AF_MODS_OVERRIDE_WARNINGS = "true";
      }
      // cfg.extraEnvironment;
      environmentFiles = lib.optional (cfg.environmentFile != null) cfg.environmentFile;
      ports = [
        "${toString cfg.ports.game}:${toString cfg.ports.game}/udp"
        "${toString cfg.ports.query}:${toString cfg.ports.query}/udp"
      ];
      volumes = [
        "${cfg.dataDir}:/data"
      ]
      ++ lib.optional (sandboxFile != null) "${sandboxFile}:${sandboxMount}:ro";
      extraOptions = [
        "--read-only"
        "--tmpfs=/tmp"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        # Same as compose's stop_grace_period. No stop signal saves the
        # world (see docs/HARDENING.md); the server exits within ~3 s.
        "--stop-timeout=30"
      ]
      ++ lib.optional (cfg.memoryMax != null) "--memory=${cfg.memoryMax}";
    };

    networking.firewall.allowedUDPPorts = mkIf cfg.openFirewall [
      cfg.ports.game
      cfg.ports.query
    ];
  };
}
