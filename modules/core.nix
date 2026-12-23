# The core: the program files starting up needs, in memory before anybody waits
# for them. Learned from your own starts (modules/memory.nix records).
#   early   as soon as the drive is there, still in the initrd: what is needed until
#           the login screen (tools/ram-core.c). It also notes which files are opened
#           before ram-recorder is there, so those get on the list too.
#   rest    once the drive has nothing else to do: what is needed after logging in
#   last    your favorite apps, so they open at once. Not protected: they are the
#           first to go when somebody needs the memory.
#   keep    up to 1 GB is protected while there is anything else to give up. It is
#           a promise, not a wall: what the core doesn't use, others use.
#   learn   a few minutes after starting, the list is written anew, so it follows
#           updates and whatever desktop you use. No program is named here.
#   pack    (ramCore.pack) the files on it are compressed harder where they lie. btrfs stored a
#           third of them as they were; less to read is what makes a USB drive fast.
# If it fails, everything starts as before, only slower.
{ config, lib, pkgs, ... }:

let
  cfg = config.ramCore;
  ram-core = pkgs.runCommandCC "ram-core" { meta.mainProgram = "ram-core"; } ''
    mkdir -p $out/bin
    $CC -O2 -Wall ${../tools/ram-core.c} -o $out/bin/ram-core -lpthread
  '';
  learn = pkgs.writeShellApplication {
    name = "ram-core-learn";
    runtimeInputs = [ pkgs.gawk pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.systemd config.nix.package ];
    text = builtins.readFile ../tools/ram-core-learn.sh;
  };
  list = "/var/lib/ram-core/list";
  packed = "/var/lib/ram-core/packed";
  # Starts in the initrd and works on while the real system takes over.
  early = {
    description = "Bring what the login screen needs into memory";
    unitConfig = {
      DefaultDependencies = false;
      IgnoreOnIsolate = true;
      SurviveFinalKillSignal = true;
    };
    serviceConfig = {
      Type = "simple"; # nothing waits for it
      ExecStart = "${lib.getExe ram-core} early /sysroot ${list} ram-core-early";
      Slice = "core.slice";
    };
  };
in
{
  options.ramCore.limitMB = lib.mkOption {
    type = lib.types.int;
    default = 1024;
    description = "How much of the core is protected.";
  };
  options.ramCore.favorites = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = "Apps to have ready after starting, most wanted first, by the name of their program.";
  };
  options.ramCore.favoritesMB = lib.mkOption {
    type = lib.types.int;
    default = 1024;
    description = "How much of the favorites is loaded at most.";
  };
  options.ramCore.pack = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      On btrfs: compress the files on the lists harder where they lie (zstd level 9).
      Their contents stay the same. It writes to the files of the Nix store, and files
      shared with snapshots get their own copy, so it is off unless you ask for it.
    '';
  };
  options.ramCore.loadMB = lib.mkOption {
    type = lib.types.int;
    default = 1536;
    description = "How much is loaded at most. What goes over the limit is ready too, but gives way first.";
  };

  config = {
    environment.systemPackages = [ ram-core ];

    # What a service reads counts as its slice's memory, also once it is done.
    systemd.slices.core = {
      description = "Program files that are always ready";
      sliceConfig.MemoryLow = "${toString cfg.limitMB}M";
    };

    boot.initrd.systemd = {
      storePaths = [ (lib.getExe ram-core) ];
      services.ram-core-early = lib.recursiveUpdate early {
        wantedBy = [ "initrd.target" ];
        unitConfig.RequiresMountsFor = [ "/sysroot/nix/store" "/sysroot/var/lib" ];
      };
    };
    # The same name here, so systemd still knows it after taking over. Nothing starts it.
    systemd.services.ram-core-early = early // { restartIfChanged = false; };

    systemd.services.ram-core = {
      description = "Bring what is needed after logging in into memory";
      wantedBy = [ "sysinit.target" ];
      unitConfig.DefaultDependencies = false;
      conflicts = [ "shutdown.target" ];
      restartIfChanged = false; # it is for starting up; an update changes nothing until then
      serviceConfig = {
        Type = "simple"; # nothing waits for it
        ExecStart = "${lib.getExe ram-core} rest ${list}";
        RemainAfterExit = true; # keeps the slice, and with it the protection
        Slice = "core.slice";
        CapabilityBoundingSet = "";
        PrivateNetwork = true;
        NoNewPrivileges = true;
      };
    };

    systemd.services.ram-favorites = lib.mkIf (cfg.favorites != [ ]) {
      description = "Have the favorite apps ready";
      wantedBy = [ "multi-user.target" ];
      restartIfChanged = false;
      serviceConfig = {
        Type = "simple";
        ExecStart = "${lib.getExe ram-core} last /var/lib/ram-core/favorites";
        IOSchedulingClass = "idle"; # whatever you do meanwhile goes first
        Nice = 19;
        CapabilityBoundingSet = "";
        PrivateNetwork = true;
        NoNewPrivileges = true;
      };
    };

    systemd.services.ram-core-learn = {
      description = "Learn what starting up needs, and pack it well";
      path = [ pkgs.btrfs-progs pkgs.util-linux pkgs.gawk ];
      serviceConfig = {
        Type = "oneshot";
        StateDirectory = "ram-core";
        Nice = 19;
        IOSchedulingClass = "idle";
        PrivateMounts = true; # the store is writable for this service only
        PrivateNetwork = true;
        Environment = "LIMIT_MB=${toString cfg.loadMB}";
      };
      script = ''
        ${lib.getExe learn} /var/log/ram > ${list}.new
        ${lib.getExe ram-core} order ${list}.new > ${list}.sorted && mv ${list}.sorted ${list}.new
        # Too little to go on (a start that was cut short): keep the list we have.
        if [ "$(wc -l < ${list}.new)" -ge 50 ] || [ ! -e ${list} ]; then mv ${list}.new ${list}; else rm ${list}.new; fi

        ${lib.optionalString (cfg.favorites != [ ]) ''
          FAVORITES="${toString cfg.favorites}" LIMIT_MB=${toString cfg.favoritesMB} ${lib.getExe learn} /var/log/ram > /var/lib/ram-core/favorites.new
          ${lib.getExe ram-core} order /var/lib/ram-core/favorites.new > /var/lib/ram-core/favorites
          rm /var/lib/ram-core/favorites.new
        ''}
        ${lib.optionalString (!cfg.pack) "exit 0"}
        [ "$(findmnt -no FSTYPE -T /nix/store)" = btrfs ] || exit 0
        [ "$(cat /sys/class/power_supply/AC/online 2>/dev/null || echo 1)" = 1 ] || exit 0
        mount -o remount,rw,bind /nix/store
        touch ${packed}
        # Each file once; its contents stay the same, only how they are stored changes.
        cat ${list} /var/lib/ram-core/favorites 2>/dev/null | cut -f2 | grep -vxFf ${packed} | while read -r file; do
          btrfs filesystem defragment -czstd -L 9 "$file" > /dev/null && echo "$file"
        done >> ${packed} || true
      '';
    };
    systemd.timers.ram-core-learn = {
      wantedBy = [ "timers.target" ];
      timerConfig.OnBootSec = "200s"; # ram-recorder writes its first notes after 180
    };
  };
}
