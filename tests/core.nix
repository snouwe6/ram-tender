# VM test for modules/core.nix: the core loads by itself at startup, begins in the
# initrd and survives the change to the real system, is protected
# when memory runs short, and learns its list from the recordings.
#   nix build .#checks.x86_64-linux.core
{ pkgs, kernelPackages }:
pkgs.testers.runNixOSTest {
  name = "core";
  nodes.machine = {
    imports = [ ../modules/core.nix ];
    boot.kernelPackages = pkgs.lib.mkForce kernelPackages;
    virtualisation.memorySize = 1536;
    virtualisation.mountHostNixStore = false;
    virtualisation.useNixStoreImage = true;
    virtualisation.writableStore = false;
    environment.systemPackages = [ pkgs.python3 ];
    zramSwap.enable = true;
    boot.kernelParams = [ "zswap.enabled=0" ];
    ramCore.limitMB = 256;
    ramCore.favorites = [ "nothing" "someapp" ];
    systemd.tmpfiles.rules = [ "d /var/log/ram 0755 root root -" ];
  };
  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.succeed("systemctl is-active ram-core") # no list yet: no failure
    machine.succeed("systemctl start ram-core-learn") # no recordings yet

    # Seven starts in which an app was used: the service has to get all the way through.
    machine.succeed("app=$(readlink -f /run/current-system/sw/bin/python3); for i in 1 2 3 4 5 6 7; do printf 'someapp\\t1\\t0\\t0\\t40\\t40\\t900\\t%s\\n' $app > /var/log/ram/files-2026-01-0$i-boot$i.tsv; done")
    machine.succeed("systemctl start ram-core-learn")
    print("RESULT favorites:", machine.succeed("cat /var/lib/ram-core/favorites").strip())
    machine.succeed("grep python3 /var/lib/ram-core/favorites")
    machine.succeed("rm /var/log/ram/files-*")

    # 200 MB that starting up "needed", and 200 MB somebody else reads
    machine.succeed("mkdir -p /var/lib/ram-core /var/files; for i in $(seq 20); do dd if=/dev/urandom of=/var/files/core$i bs=1M count=10 status=none; dd if=/dev/urandom of=/var/files/other$i bs=1M count=10 status=none; done")
    machine.succeed("for i in $(seq 20); do printf '%s\t/var/files/core%s\n' $((i > 10 ? 100 : 1)) $i; done > /var/lib/ram-core/list; for i in $(seq 20); do printf '0\t/var/files/other%s\n' $i; done > /var/other; sync")
    machine.shutdown()
    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.wait_until_succeeds("journalctl -b -u ram-core | grep '20 files, 200 MB'", 60)
    machine.wait_until_succeeds("test -s /run/ram-core-early", 60)
    logged = lambda what: float(machine.succeed(f"journalctl -b -o short-monotonic --no-pager | grep -m1 '{what}'").split("]")[0].strip("[ "))
    print("RESULT early loading began at", logged("Started Bring what the login screen needs"), "s, the real system took over at", logged("Switching root"))
    assert logged("Started Bring what the login screen needs") < logged("Switching root"), "it began too late"
    print(machine.succeed("journalctl -b -u ram-core -u ram-core-early -o short-monotonic --no-pager"))
    machine.succeed("journalctl -b -u ram-core-early | grep '10 files, 100 MB'") # only the first part
    noted = machine.succeed("cat /run/ram-core-early").splitlines()
    print("RESULT", len(noted), "files noted, such as", noted[:2])
    assert all(line.split("\t")[1].startswith("/nix/store/") for line in noted), "names it can't use later"
    # systemd-logind only runs in the real system: noting went on after the change
    assert any("systemd-logind" in line for line in noted), "it didn't survive the change"
    assert machine.succeed("systemctl show -p Result --value ram-core-early").strip() == "success"
    held = lambda which: int(machine.succeed(f"ram-core held {which}").split()[0])
    core = held("/var/lib/ram-core/list")
    assert core == 200, f"only {core} MB of the core was loaded at startup"
    assert int(machine.succeed("cat /sys/fs/cgroup/core.slice/memory.current")) > 190 << 20, "it isn't counted as the core's"
    assert machine.succeed("cat /sys/fs/cgroup/core.slice/memory.low").strip() == str(256 << 20)

    machine.succeed("ram-core rest /var/other")
    print("before:", held("/var/lib/ram-core/list"), "MB core,", held("/var/other"), "MB other")
    # Something wants so much that only the core still fits beside it. Its memory
    # doesn't compress, so zram is no way out.
    free = "awk '/^MemAvailable/{print int($2/1024)}' /proc/meminfo"
    wanted = int(machine.succeed(free)) - 260
    print("available", machine.succeed(free).strip(), "MB, the hog takes", wanted)
    machine.succeed(f"systemd-run --unit=hog python3 -c 'import os,time; b = [os.urandom(1 << 20) for _ in range({wanted})]; time.sleep(999)'")
    machine.sleep(12)
    core, other = held("/var/lib/ram-core/list"), held("/var/other")
    print(machine.succeed("free -m; cat /sys/fs/cgroup/core.slice/memory.events"))
    print(f"RESULT memory short: {core} of 200 MB core kept, {other} of 200 MB other kept", machine.succeed("systemctl is-active hog"))
    assert core > 170, "the core was given up"
    assert other < 100, "the test was too easy: nothing had to go"
  '';
}
