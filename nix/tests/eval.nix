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
      (c defaults).image == "ghcr.io/stark-cybertech/abiotic-factor-server:0.1.0";
    defaultUser = (c defaults).user == "10000:10000";
    defaultHardening = lib.all (has (c defaults).extraOptions) hardening;
    defaultStop = has (c defaults).extraOptions "--stop-signal=SIGINT"
      && has (c defaults).extraOptions "--stop-timeout=120";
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
    defaultTimeoutStop = (unit defaults).serviceConfig.TimeoutStopSec == 150;

    # The rendered podman command line carries every hardening flag.
    unitScriptHardened =
      let s = lib.replaceStrings [ "'" ] [ "" ] (unit defaults).script;
      in lib.all (f: lib.hasInfix f s) (hardening ++ [
        "-u 10000:10000"
        "-v /var/lib/abiotic-factor:/data"
        "-p 7777:7777/udp"
        "-p 27015:27015/udp"
        "--stop-signal=SIGINT"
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

    # No password options exist at all.
    noPasswordOptions =
      let names = lib.attrNames (eval { }).services.abiotic-factor;
      in !(lib.any (n: lib.hasInfix "assword" n) names);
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
