# VM test for modules/memory.nix: three stand-in apps
# with 300 MB each, one on screen, one out of sight, one out of sight but busy.
# A program inside the one on screen has a group of its own, as in kitty.
# Then a program without a window suddenly wants 800 MB.
#   nix build .#checks.x86_64-linux.memory
{ pkgs, kernelPackages }:
let
  # What Umbriel says about its windows, as the tender reads it.
  umbriel = pkgs.writeShellScriptBin "umbriel" ''
    pid=$(systemctl show used -p MainPID --value)
    echo '{"data":[{"title":"a \"focused\":true } trap","focused":true,"fullscreen":false,"pid":'$pid',"visible":true}]}'
    sleep infinity
  '';
in
pkgs.testers.runNixOSTest {
  name = "memory";
  nodes.machine = {
    imports = [ ../modules/memory.nix ];
    boot.kernelPackages = pkgs.lib.mkForce kernelPackages;
    virtualisation.memorySize = 2560;
    zramSwap.enable = true;
    boot.kernelParams = [ "zswap.enabled=0" ];
    environment.systemPackages = [ pkgs.python3 umbriel ];
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed("dd if=/dev/urandom of=/var/cached bs=1M count=200 && sync && cat /var/cached > /dev/null")
    app = "import time\nb = bytearray(b'idle app memory ') * (300 << 16)\nwhile True:\n    BUSY\n    time.sleep(0.5)"
    machine.succeed("cat > /run/idle.py <<'P'\n" + app.replace("BUSY", "pass") + "\nP")
    machine.succeed("cat > /run/busy.py <<'P'\n" + app.replace("BUSY", "sum(b[::4096])") + "\nP")
    # Like kitty: what runs in the terminal is its child, but in another group than its window.
    inside = "import subprocess\nsubprocess.Popen('exec systemd-run --scope --slice=app.slice --unit=inside python3 /run/small.py', shell=True)\n"
    machine.succeed("cat > /run/used.py <<'P'\n" + inside + app.replace("BUSY", "pass") + "\nP")
    machine.succeed("cat > /run/small.py <<'P'\n" + app.replace("300", "120").replace("BUSY", "pass") + "\nP")
    for name, program in (("used", "used"), ("hidden", "idle"), ("busy", "busy")):
        machine.succeed(f"systemd-run -E PATH=/run/current-system/sw/bin --slice=app.slice --unit={name} python3 /run/{program}.py")
    machine.sleep(4)

    def anon(name, kind="service"):
        return int(machine.succeed(f"awk '/^anon /{{print int($2/1048576)}}' /sys/fs/cgroup/app.slice/{name}.{kind}/memory.stat"))

    cached = "awk '/^Cached/{print int($2/1024)}' /proc/meminfo"
    before = int(machine.succeed(cached))
    assert machine.succeed("cat /sys/kernel/mm/transparent_hugepage/khugepaged/max_ptes_none").strip() == "409"
    machine.succeed("RAM_TENDER_SLICE=/sys/fs/cgroup/app.slice systemd-run -E RAM_TENDER_SLICE=/sys/fs/cgroup/app.slice -E PATH=/run/current-system/sw/bin -E XDG_RUNTIME_DIR=/run --unit=tender ram-tender -v")
    machine.sleep(8)
    print("at first:", anon("used"), anon("hidden"), anon("busy"))
    assert int(machine.succeed("cat /sys/fs/cgroup/app.slice/used.service/memory.low")) > 500 << 20, "the app in use is not protected"
    low = int(machine.succeed("cat /sys/fs/cgroup/app.slice/inside.scope/memory.low"))
    print("inside the app in use:", anon("inside", "scope"), "MB, protected", low >> 20)
    assert low > 500 << 20, "what runs inside the app in use is not protected"
    half = int(machine.succeed("awk '/MemTotal/{print $2 * 1024 / 2}' /proc/meminfo"))
    assert int(machine.succeed("cat /sys/fs/cgroup/app.slice/memory.low")) <= half + (4 << 20), "together they protect too much"
    grow = "import time\nb = bytearray()\nfor i in range(16):\n    b += bytes([i + 1]) * (50 << 20)\n    time.sleep(1)\ntime.sleep(999)"
    machine.succeed("cat > /run/grow.py <<'P'\n" + grow + "\nP\nsystemd-run --slice=app.slice --unit=grow python3 /run/grow.py")
    rooms, waited = set(), machine.succeed("awk '/some/{print $5}' /proc/pressure/memory").strip()
    for _ in range(9):
        machine.sleep(4)
        rooms.add(machine.succeed("awk -F'\t' '$1==\"room\"{print $2}' /run/ram-tender/state").strip())
    print("made room for", rooms, "| stalls before and after:", waited, machine.succeed("awk '/some/{print $5}' /proc/pressure/memory").strip())
    print(machine.succeed("cat /run/ram-tender/state /run/ram-tender/log"))
    assert "grow" in rooms, "the growing program was not noticed"
    assert anon("grow") > 780, f"the heavy task was squeezed itself: {anon('grow')} MB"
    print(machine.succeed("journalctl -u tender -o cat --no-pager | tail -60; free -m"))
    used, hidden, busy = anon("used"), anon("hidden"), anon("busy")
    after = int(machine.succeed(cached))
    print(f"RESULT used {used} hidden {hidden} busy {busy} MB, cache {before} -> {after}")
    assert used > 290, "the app in use lost memory"
    assert anon("inside", "scope") > 110, "what runs inside the app in use lost memory"
    assert hidden < 100, "the hidden app was not squeezed"
    assert busy > 200, "a busy app was squeezed over and over"
    assert after > before - 40, "file cache was dropped"
    machine.succeed("systemctl stop tender")
    assert machine.succeed("cat /sys/fs/cgroup/app.slice/memory.low").strip() == "0", "protection left behind"
  '';
}
