# Evaluation-only test of nix/module.nix: builds no image, pulls nothing,
# downloads no game. It evaluates two NixOS configurations and asserts the
# generated container definition and systemd unit.
{ pkgs, lib, nixosSystem, module }:

let
  eval = extra: (nixosSystem {
    inherit (pkgs.stdenv.hostPlatform) system;
    modules = [
      module
      {
        boot.isContainer = true; # no bootloader / filesystems needed
        system.stateVersion = "25.11";
        virtualisation.oci-containers.backend = "podman";
      }
      extra
    ];
  }).config;

  defaults = eval { services.abiotic-factor.enable = true; };

  custom = eval {
    services.abiotic-factor = {
      enable = true;
      serverName = "Test Facility";
      maxPlayers = 4;
      ports = { game = 7787; query = 27025; };
      openFirewall = true;
      environmentFile = "/run/agenix/af.env";
      dataDir = "/srv/af";
      worldSaveName = "Lab2";
      autoUpdate = false;
      extraArgs = [ "-PlatformLimited=PC" "-UseLocalIPs" ];
      extraEnvironment.TZ = "Europe/Berlin";
      memoryMax = "8g";
    };
  };

  # --- sandbox settings ------------------------------------------------------
  sandbox = eval {
    services.abiotic-factor = {
      enable = true;
      sandboxSettings = {
        GameDifficulty = 2;
        LootRespawnEnabled = true;
        EnemySpawnRate = 1.5;
        BonusPerkPoints = -2;
        GameDificulty = 3; # typo on purpose: must warn, not fail
      };
    };
  };
  sandboxAllDefaults = eval {
    services.abiotic-factor = { enable = true; sandboxSettings = { }; };
  };
  sandboxFromFile = eval {
    services.abiotic-factor = { enable = true; sandboxSettingsFile = "/etc/af/SandboxSettings.ini"; };
  };
  sandboxBoth = eval {
    services.abiotic-factor = {
      enable = true;
      sandboxSettings = { };
      sandboxSettingsFile = "/etc/af/SandboxSettings.ini";
    };
  };
  sandboxArgConflict = eval {
    services.abiotic-factor = {
      enable = true;
      sandboxSettings = { };
      extraArgs = [ "-sandboxinipath=Config/x.ini" ];
    };
  };
  sandboxBadKey = eval {
    services.abiotic-factor = { enable = true; sandboxSettings."Bad Key" = 1; };
  };

  # --- mods ------------------------------------------------------------------
  modded = eval {
    services.abiotic-factor = {
      enable = true;
      mods = [ 6472275 6472552 ];
      modInstallTimeout = 600;
      overrideModWarnings = true;
      modsBackup = false;
      extraArgs = [ "-PlatformLimited=PC" ];
    };
  };
  modsNoBackupOnly = eval {
    services.abiotic-factor = { enable = true; modsBackup = false; };
  };
  modsDuplicate = eval {
    services.abiotic-factor = { enable = true; mods = [ 1 2 1 ]; };
  };
  modsTokenInEnv = eval {
    services.abiotic-factor = { enable = true; extraEnvironment.AF_MODIO_TOKEN = "x"; };
  };
  modsTokenInArgs = eval {
    services.abiotic-factor = { enable = true; extraArgs = [ "-ModioToken=x" ]; };
  };
  modsArgConflict = eval {
    services.abiotic-factor = { enable = true; mods = [ 1 ]; extraArgs = [ "-mods=2" ]; };
  };
  modsArgNoConflictWithoutMods = eval {
    services.abiotic-factor = { enable = true; extraArgs = [ "-Mods=2" ]; };
  };

  failedAssertions = cfg: map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
  failsWith = cfg: infix: lib.any (lib.hasInfix infix) (failedAssertions cfg);

  iniText = cfg: cfg.services.abiotic-factor.internal.sandboxIniText;
  iniLines = text: lib.filter (l: l != "") (lib.splitString "\n" text);
  # Key=Value lines of the shipped example, i.e. the game's defaults.
  exampleLines = lib.filter (l: builtins.match "[A-Za-z].*" l != null)
    (lib.splitString "\n" (builtins.readFile ../../SandboxSettings.ini.example));

  sandboxMountOf = cfg: lib.findFirst (v: lib.hasSuffix ":/config/SandboxSettings.ini:ro" v) null (c cfg).volumes;

  c = cfg: cfg.virtualisation.oci-containers.containers.abiotic-factor;
  unit = cfg: cfg.systemd.services.podman-abiotic-factor;

  hardening = [
    "--read-only"
    "--tmpfs=/tmp"
    "--cap-drop=ALL"
    "--security-opt=no-new-privileges"
  ];

  has = list: x: builtins.elem x list;

  tests = {
    # --- defaults ------------------------------------------------------------
    defaultImagePinned =
      (c defaults).image == "ghcr.io/stark-cybertech/abiotic-factor-server:0.3.0";
    defaultUser = (c defaults).user == "10000:10000";
    defaultHardening = lib.all (has (c defaults).extraOptions) hardening;
    defaultStop = has (c defaults).extraOptions "--stop-timeout=30";
    defaultNoMemory = !(lib.any (lib.hasPrefix "--memory") (c defaults).extraOptions);
    defaultNoUserns = !(lib.any (lib.hasPrefix "--userns") (c defaults).extraOptions);
    defaultPorts = (c defaults).ports == [ "7777:7777/udp" "27015:27015/udp" ];
    defaultVolume = (c defaults).volumes == [ "/var/lib/abiotic-factor:/data" ];
    defaultEnv = (c defaults).environment == {
      AF_SERVER_NAME = "Abiotic Factor Server";
      AF_MAX_PLAYERS = "6";
      AF_GAME_PORT = "7777";
      AF_QUERY_PORT = "27015";
      AF_WORLD_SAVE_NAME = "Cascade";
      AF_AUTO_UPDATE = "true";
      AF_VALIDATE_FILES = "false";
      AF_EXTRA_ARGS = "";
    };
    defaultNoEnvFile = (c defaults).environmentFiles == [ ];
    defaultFirewallClosed = defaults.networking.firewall.allowedUDPPorts == [ ];
    defaultTmpfiles =
      let d = defaults.systemd.tmpfiles.settings."10-abiotic-factor"."/var/lib/abiotic-factor".d;
      in d.user == "10000" && d.group == "10000" && d.mode == "0750";
    # systemd must outlast podman's own stop timeout.
    defaultTimeoutStop = (unit defaults).serviceConfig.TimeoutStopSec > 30;

    # The rendered podman command line carries every hardening flag.
    unitScriptHardened =
      let s = lib.replaceStrings [ "'" ] [ "" ] (unit defaults).script;
      in lib.all (f: lib.hasInfix f s) (hardening ++ [
        "-u 10000:10000"
        "-v /var/lib/abiotic-factor:/data"
        "-p 7777:7777/udp"
        "-p 27015:27015/udp"
        "--stop-timeout=30"
      ]);

    # --- custom --------------------------------------------------------------
    customEnv = (c custom).environment == {
      AF_SERVER_NAME = "Test Facility";
      AF_MAX_PLAYERS = "4";
      AF_GAME_PORT = "7787";
      AF_QUERY_PORT = "27025";
      AF_WORLD_SAVE_NAME = "Lab2";
      AF_AUTO_UPDATE = "false";
      AF_VALIDATE_FILES = "false";
      AF_EXTRA_ARGS = "-PlatformLimited=PC -UseLocalIPs";
      TZ = "Europe/Berlin";
    };
    customPorts = (c custom).ports == [ "7787:7787/udp" "27025:27025/udp" ];
    customVolume = (c custom).volumes == [ "/srv/af:/data" ];
    customMemory = has (c custom).extraOptions "--memory=8g";
    customHardeningKept = lib.all (has (c custom).extraOptions) hardening;
    customFirewall = lib.sort (a: b: a < b) custom.networking.firewall.allowedUDPPorts == [ 7787 27025 ];
    customTmpfiles = custom.systemd.tmpfiles.settings."10-abiotic-factor" ? "/srv/af";

    # environmentFile stays a plain path string: never copied to the store.
    envFilePassedThrough = map toString (c custom).environmentFiles == [ "/run/agenix/af.env" ];
    envFileNotInStore = lib.all (p: !(lib.hasPrefix builtins.storeDir (toString p))) (c custom).environmentFiles;
    envFileInUnit =
      let s = lib.replaceStrings [ "'" ] [ "" ] (unit custom).script;
      in lib.hasInfix "--env-file /run/agenix/af.env" s || lib.hasInfix "--env-file=/run/agenix/af.env" s;
    # No secret value can appear in the unit: only the file path does.
    customImageNotOverridden = (c custom).image == (c defaults).image;

    # --- sandbox settings ----------------------------------------------------
    defaultSandboxUnmanaged = iniText defaults == null && sandboxMountOf defaults == null;
    defaultNoAssertionFails = failedAssertions defaults == [ ] && failedAssertions custom == [ ];
    defaultNoWarnings = defaults.warnings == [ ];

    sandboxEnv = (c sandbox).environment.AF_SANDBOX_INI == "/config/SandboxSettings.ini";
    sandboxMountFromStore =
      let m = sandboxMountOf sandbox;
      in m != null && lib.hasPrefix builtins.storeDir m && lib.hasInfix "-SandboxSettings.ini:" m;
    sandboxDataVolumeKept = lib.head (c sandbox).volumes == "/var/lib/abiotic-factor:/data";
    sandboxHeaderFirst = lib.hasPrefix "[SandboxSettings]\n" (iniText sandbox);
    sandboxValuesRendered = lib.all (l: builtins.elem l (iniLines (iniText sandbox))) [
      "GameDifficulty=2"
      "LootRespawnEnabled=True"
      "EnemySpawnRate=1.5"
      "BonusPerkPoints=-2"
      "HardcoreMode=False" # untouched default is still written
      "DamageToAlliesMultiplier=0.5"
      "GameDificulty=3"
    ];
    sandboxOverridesDefault = !(builtins.elem "GameDifficulty=1" (iniLines (iniText sandbox)));
    sandboxUnknownKeyWarns =
      lib.any (w: lib.hasInfix "'GameDificulty' is not a known sandbox setting" w) sandbox.warnings
      && lib.length sandbox.warnings == 1;
    sandboxNoAssertionFails = failedAssertions sandbox == [ ];
    sandboxInUnit = lib.hasInfix ":/config/SandboxSettings.ini:ro" (unit sandbox).script;

    # The defaults rendered by Nix are exactly the shipped example's values.
    sandboxDefaultsMatchExample =
      lib.sort (a: b: a < b) (lib.tail (iniLines (iniText sandboxAllDefaults)))
      == lib.sort (a: b: a < b) exampleLines;
    sandboxExampleHas49Keys = lib.length exampleLines == 49;

    sandboxFileMounted =
      sandboxMountOf sandboxFromFile == "/etc/af/SandboxSettings.ini:/config/SandboxSettings.ini:ro"
      && (c sandboxFromFile).environment.AF_SANDBOX_INI == "/config/SandboxSettings.ini"
      && iniText sandboxFromFile == null;

    sandboxBothRejected = failsWith sandboxBoth "not both";
    sandboxArgConflictRejected = failsWith sandboxArgConflict "remove -SandboxIniPath= from extraArgs";
    sandboxBadKeyRejected = failsWith sandboxBadKey "invalid key(s) Bad Key";

    # --- mods ----------------------------------------------------------------
    defaultNoModEnv = !(lib.any (lib.hasPrefix "AF_MOD") (lib.attrNames (c defaults).environment));
    modsEnv =
      let e = (c modded).environment;
      in e.AF_MODS == "6472275;6472552"
        && e.AF_MOD_INSTALL_TIMEOUT == "600"
        && e.AF_MODS_OVERRIDE_WARNINGS == "true"
        && e.AF_MODS_BACKUP == "false"
        && e.AF_EXTRA_ARGS == "-PlatformLimited=PC"
        && !(e ? AF_MODIO_TOKEN);
    modsNoAssertionFails = failedAssertions modded == [ ] && modded.warnings == [ ];
    # Backup off must reach the launcher even with no mods (removing every
    # mod is a change); nothing else appears.
    modsBackupOffWithoutMods =
      let e = (c modsNoBackupOnly).environment;
      in e.AF_MODS_BACKUP == "false" && !(e ? AF_MODS);
    modsDuplicateRejected = failsWith modsDuplicate "duplicate mod ID(s) 1";
    modsTokenInEnvRejected = failsWith modsTokenInEnv "do not put AF_MODIO_TOKEN in extraEnvironment";
    modsTokenInArgsRejected = failsWith modsTokenInArgs "remove -ModioToken= from extraArgs";
    modsArgConflictRejected = failsWith modsArgConflict "the mods options set them";
    modsArgsAllowedWithoutMods = failedAssertions modsArgNoConflictWithoutMods == [ ];

    # No password or token options exist at all.
    noPasswordOptions =
      let names = lib.attrNames (eval { }).services.abiotic-factor;
      in !(lib.any (n: lib.hasInfix "assword" n || lib.hasInfix "oken" n) names);
  };

  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) tests);
in
if failed != [ ] then
  throw "nix/tests/eval.nix: failed: ${lib.concatStringsSep ", " failed}"
else
  pkgs.runCommand "abiotic-factor-module-eval" { } ''
    echo "${toString (lib.length (lib.attrNames tests))} module eval assertions passed:" > $out
    echo "${lib.concatStringsSep " " (lib.attrNames tests)}" >> $out
    cat $out
  ''
