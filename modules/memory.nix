# Memory, app by app, with what the kernel already has:
#   ram-tender     (tools/ram-tender.c) protects the app you're using and squeezes
#                  the ones you can't see into compressed RAM, backing off as soon
#                  as one wants its memory back. The ideas come from macOS
#                  (compressor, pressure levels), Android (cached apps), Windows
#                  (memory priorities) and Meta's Senpai (0.1 % stall as the limit).
#   heavy tasks    anything that suddenly grows gets room: the others step aside.
#   make-room      the same, by hand, before you start something big.
#   ram why        what is held, for whom, and why. Also on the bar's memory panel.
#   files cached   are left alone: re-reading them over USB 2.0 is the slow part.
#   huge pages     that are mostly empty are split again when memory is short.
# The gauge and pop-up for the Noctalia bar are in noctalia/memory.
# Watch it work: systemctl --user stop ram-tender; ram-tender -v
{ config, lib, pkgs, ... }:

let
  ram-tender = pkgs.runCommandCC "ram-tender" { meta.mainProgram = "ram-tender"; } ''
    mkdir -p $out/bin
    $CC -O2 -Wall ${../tools/ram-tender.c} -o $out/bin/ram-tender
  '';
  make-room = pkgs.writeShellApplication {
    name = "make-room";
    runtimeInputs = [ pkgs.gawk pkgs.systemd ];
    text = ''
      free() { awk '/^MemAvailable/{printf "%.1f GB", $2/1048576}' /proc/meminfo; }
      before=$(free)
      systemctl --user kill -s USR1 ram-tender
      sleep 21
      echo "Available: $before before, $(free) now"
    '';
  };
  ram-recorder = pkgs.runCommandCC "ram-recorder" { meta.mainProgram = "ram-recorder"; } ''
    mkdir -p $out/bin
    $CC -O2 -Wall ${../tools/ram-recorder.c} -o $out/bin/ram-recorder
  '';
  ram = pkgs.writeShellApplication {
    name = "ram";
    runtimeInputs = [ pkgs.gawk pkgs.coreutils pkgs.findutils pkgs.gnused ];
    text = builtins.readFile ../tools/ram.sh;
  };
  launch-time = pkgs.writeShellApplication {
    name = "launch-time";
    runtimeInputs = [ pkgs.gawk pkgs.jq pkgs.procps pkgs.util-linux ];
    bashOptions = [ ];
    text = builtins.readFile ../tools/launch-time.sh;
  };
in
{
  environment.systemPackages = [ ram-tender make-room ram launch-time ];

  # Measuring first (`ram report`): names, sizes and times, on this computer only.
  systemd.services.ram-recorder = {
    description = "Write down how memory and the drive are used";
    wantedBy = [ "sysinit.target" ]; # early, to see what starting up needs
    after = [ "local-fs.target" "systemd-tmpfiles-setup.service" ];
    before = [ "basic.target" ];
    unitConfig.DefaultDependencies = false;
    conflicts = [ "shutdown.target" ];
    restartIfChanged = false; # a new one would write over what this one saw since starting
    serviceConfig = {
      ExecStart = "${lib.getExe ram-recorder} /var/log/ram";
      ExecStartPre = "-${pkgs.findutils}/bin/find /var/log/ram -name '*.tsv*' -mtime +30 -delete";
      LogsDirectory = "ram";
      LogsDirectoryMode = "0750";
      Group = "users";
      # Only what it needs: see every open, look at the files behind them.
      CapabilityBoundingSet = [ "CAP_SYS_ADMIN" "CAP_DAC_READ_SEARCH" "CAP_SYS_PTRACE" ];
      PrivateNetwork = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      Nice = 10;
      IOSchedulingClass = "idle";
      MemoryMax = "64M";
      LimitNOFILE = 2048;
      Restart = "on-failure";
      RestartSec = 30;
    };
  };

  systemd.user.services.ram-tender = {
    description = "Protect the app in use, squeeze the ones out of sight";
    wantedBy = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    path = [ config.programs.umbriel.package or pkgs.emptyDirectory pkgs.libnotify "/run/current-system/sw" ]; # `umbriel subscribe`, warnings
    serviceConfig = {
      ExecStart = lib.getExe ram-tender;
      Restart = "on-failure";
      RestartSec = 10;
      Slice = "session.slice"; # not one of the apps it looks after
      Nice = 5;
    };
  };

  # Huge pages make programs faster, but one byte used keeps 2 MB busy. Out of
  # the box the kernel may split the empty ones when memory is short, yet at 511
  # none ever counts as empty enough (0 split here). 409 of 512 = 80 % empty.
  systemd.tmpfiles.rules = [
    "w! /sys/kernel/mm/transparent_hugepage/khugepaged/max_ptes_none - - - - 409"
  ];
}
