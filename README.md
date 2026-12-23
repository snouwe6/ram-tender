# ram-tender

Memory management for NixOS that knows which app you are using, and a start-up that doesn't wait for a slow drive.

It was built for one laptop: 16 GB of RAM, and the whole system on an SSD in a USB enclosure that runs at **USB 2.0 speed**, about 40 MB/s. On a machine like that, almost everything that feels slow is a program waiting for the drive. So the idea is simple:

> Unused RAM is wasted RAM, but no app should ever have to fight for air.

RAM that nobody needs is filled with files you are about to need. The moment something does need the room, it gets it.

## What it changed

All measured on that laptop on 23 December 2026. Details, including what went wrong, are in [docs/MEASUREMENTS.md](docs/MEASUREMENTS.md).

| | Before | After |
|---|---|---|
| Login screen starts, counted from the kernel | 32.6 to 35.2 s | **20.7 s** |
| Opening a Chromium-based browser, first time after a start | 15.7 s | **4.0 s** |
| Read from the drive while it opened | 390 MB | 56 MB |

These are single runs on one computer, not a benchmark. On a fast internal SSD you should expect to gain much less.

## What is in it

| Part | What it does |
|---|---|
| **ram-tender** | Protects the app in front of you and squeezes the ones you can't see into compressed RAM |
| **ram-core** | Loads what starting up needs before anything asks for it, then your favorite apps |
| **ram-recorder** | Writes down which files are opened and when, so the core can learn its list |
| **`ram`** | Shows who holds your memory and why, in plain words |
| **`make-room`** | Pushes the other apps aside before you start something big |
| **`launch-time`** | Measures how long an app takes until its window is there |
| **noctalia/memory** | A gauge and a panel for the [Noctalia](https://github.com/noctalia-dev/noctalia) bar |

None of it replaces anything in the kernel. It only uses what Linux already offers, and if a part fails, the computer works as it did before, only slower.

## How it works, in short

### While you work: ram-tender

Linux treats all memory more or less alike. It doesn't know that one window is in front of you and another has been hidden for an hour. `ram-tender` tells it.

- **The app you are using is protected.** Its memory goes last.
- **An app you can't see is squeezed after a while**, a little at a time, into [zram](https://docs.kernel.org/admin-guide/blockdev/zram.html): it stays in RAM, but compressed. On the test laptop, browser memory shrank to about a fifth.
- **Feedback decides how far it goes.** If an app stalls or wants its memory back, it is left alone, for longer each time.
- **A heavy task gets room by itself.** Any program that suddenly grows by 512 MB counts: a game, a virtual machine, a build. There is no list of names.
- **Files in memory are left alone**, because reading them again is the slow part.

### While it starts: ram-core

A start normally reads thousands of files, one small piece at a time, each when some program asks for it. `ram-core` reads them all early, sixteen at once and in the order they lie on the drive.

1. **As soon as the drive can be read**, still in the initrd, it loads what is needed until you log in.
2. **Once the drive is quiet**, it loads what is needed after that.
3. **Last come your favorites**, so they open quickly.

It learns the list from your own starts. No program is named in the code, except the few that only read files on behalf of others.

Up to 1 GB of this is protected. That is a promise, not a wall: when other programs truly need the memory, the kernel can still take it.

[docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) explains each part in detail: every threshold, and the reason for it.

## What you need

- **NixOS**, x86_64, with the systemd initrd (the default in current unstable).
- **A recent kernel.** `cachestat` needs 6.5; `memory.reclaim` with `swappiness=max` needs a newer one. It is tested with `linuxPackages_latest`.
- **zram** as swap, for ram-tender.
- **Umbriel**, for ram-tender. It asks this compositor which windows are visible. See [Another desktop](#another-desktop).
- **btrfs**, only if you want `ramCore.pack`.

`ram-core` doesn't depend on any desktop.

## Install

```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.ram-tender.url = "github:snouwe6/ram-tender";

  outputs = { nixpkgs, ram-tender, ... }: {
    nixosConfigurations.my-computer = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        ram-tender.nixosModules.default
        {
          # Compressed swap in RAM; ram-tender squeezes into this.
          zramSwap = { enable = true; memoryPercent = 100; };
          boot.kernel.sysctl = {
            "vm.swappiness" = 180;   # zram is cheap, so use it early
            "vm.page-cluster" = 0;   # no read-ahead from zram
          };
          boot.kernelParams = [ "zswap.enabled=0" ]; # don't compress twice

          # Apps to have ready after starting, most wanted first.
          ramCore.favorites = [ "firefox" ];
        }
      ];
    };
  };
}
```

You can also take only one half: `nixosModules.memory`, or `nixosModules.core`, which needs the recorder that comes with `memory`.

**It needs a few starts to learn.** The first start only records. The list is written about 200 seconds after starting, so leave the computer on for four minutes. From the next start on, files are loaded early. A favorite is learned once you have used it.

### Options

| Option | Default | Meaning |
|---|---|---|
| `ramCore.limitMB` | 1024 | How much of the core is protected |
| `ramCore.loadMB` | 1536 | How much is loaded at most; what is over the limit gives way first |
| `ramCore.favorites` | `[ ]` | Names of programs. Part of the name is enough: `"firefox"` also finds a wrapped Firefox |
| `ramCore.favoritesMB` | 1024 | How much of the favorites is loaded at most |
| `ramCore.pack` | `false` | Compress the listed files harder where they lie, on btrfs. Read [the warning](docs/HOW-IT-WORKS.md#packing) first |

## Is it working?

```console
$ ram why                       # who holds what, and why
$ ram report                    # what was read from the drive, and for whom
$ launch-time firefox           # seconds until the window is there (Umbriel only)
$ journalctl -b -u ram-core-early -u ram-core -u ram-favorites
$ systemctl --user stop ram-tender; ram-tender -v   # watch it decide
```

## Another desktop

`ram-tender` runs `umbriel subscribe windows` and reads one line of JSON for every change:

```json
{"data":[{"pid":1234,"title":"…","app_id":"…","focused":true,"visible":true,"fullscreen":false}]}
```

Any program called `umbriel` in its `PATH` that prints such lines will do, so a small script around your compositor's own window list should be enough. The VM test does exactly that. Every app must also run in its own cgroup under `app.slice`, which is what systemd-based launchers do.

If the window list stops, ram-tender stops squeezing, because it no longer knows what is hidden.

The [timeline](docs/TIMELINE.md) tells how it came to be, step by step.

## Privacy

`ram-recorder` runs as root and sees every file that is opened on the file system with the Nix store. It writes names, sizes and times to `/var/log/ram`, never contents. Your own documents appear only as `(yours)`, and app data by its folder. Members of the group `users` can read it. Files older than 30 days are removed when the recorder starts. Nothing is sent anywhere: the recorder and the loaders run without a network.

Those files do show which programs you use and when, so think before you share them.

## Limits

- It has been used on **one laptop**. The VM tests cover the logic, not your hardware.
- It makes the *first* launch faster. A second launch was already quick.
- Open a favorite seconds after logging in, and it may still be loading.
- After an update many files have moved. The list follows by name, but the first start after a big update can be slower.
- Short sessions teach it nothing: the list is only written after 200 seconds.
- It can't speed up the firmware or the boot menu. On the test laptop those take 17 to 20 seconds.
- A faster cable may beat all of this. Check `cat /sys/bus/usb/devices/*/speed`: 480 means USB 2.0.

## Tests

```console
$ nix flake check -L
```

- `lists`: what goes on the list, and loading it. Two of its 32 checks need a real drive and are skipped in Nix's sandbox; `bash tests/ram-core.sh` in a normal folder runs them all.
- `core`: a VM starts, loads its core from the initrd, and then runs short of memory.
- `memory`: a VM with an app in use, a hidden one, a busy one, and one that suddenly wants 800 MB.

## Where the ideas come from

The code is new; the ideas are not.

- **macOS**: compress first, and act by pressure levels.
- **Windows**: memory priorities, and SuperFetch, which fills free memory with what you will probably need.
- **Android**: apps in the background are cached, and the first to give way.
- **Meta's Senpai and TMO**: squeeze until an app stalls 0.1 % of the time, and no further.
- **Google's far memory**: idle memory is worth compressing, if you watch how much comes back.
- **preload** and **vmtouch**: reading files before they are needed.

## Licence

[MIT](LICENSE)
