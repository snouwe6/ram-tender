# How it works

- [The problem](#the-problem)
- [ram-tender: while you work](#ram-tender-while-you-work)
- [ram-recorder: writing down what happens](#ram-recorder-writing-down-what-happens)
- [The list: what to load, and when](#the-list-what-to-load-and-when)
- [ram-core: loading it](#ram-core-loading-it)
- [Favorites](#favorites)
- [Packing](#packing)
- [When something goes wrong](#when-something-goes-wrong)

## The problem

Two kinds of memory matter here.

**App memory** is what programs have made themselves: open tabs, undo history, game worlds. It exists nowhere else, so it can only be compressed or written to swap.

**File memory** (the page cache) is a copy of files on the drive: programs, libraries, fonts. It can be dropped at any moment, because it can be read again.

Dropping a file is free on a fast SSD. On a drive that gives 40 MB/s, and takes about 0.8 ms for every 4 KB piece that is missing, it is the most expensive thing the system can do. Compressed app memory comes back from zram in microseconds.

So on a slow drive the usual advice is upside down: **compress idle apps early, and hold on to files.**

## ram-tender: while you work

[`tools/ram-tender.c`](../tools/ram-tender.c) is one small program that runs as you, without root. systemd gives every app its own cgroup, and you may change the settings of your own. Every 5 seconds it looks at each one.

### Protecting

It sets `memory.low`, which tells the kernel to take memory elsewhere first.

| App | Protected |
|---|---|
| In front | up to half of all RAM, its files included |
| Visible, not in front | 256 MB |
| Hidden | nothing |

### Squeezing

It writes to `memory.reclaim` with `swappiness=max`. That means: this much, and app memory only, no files. How soon and how much depends on the memory that is still available:

| Available | Hidden for at least | Taken every 5 s |
|---|---|---|
| over 60 % | 15 minutes | 3 % |
| 40 to 60 % | 3 minutes | 6 % |
| under 40 % | 30 seconds | 15 % |

- An app that is **busy out of sight** (over 3 % of a core: music, a build) only loses about 1 %, its coldest part, and only below 60 %.
- An app **on screen** is only touched below 40 %, by 0.5 % if it is in front and 2 % if not.
- **On battery** it waits three times as long and takes half, because compressing costs power. Below 25 % available that no longer counts.

### Backing off

After each squeeze it checks how the app took it. If the app stalled for more than 0.1 % of the time, or fetched back more than a quarter of what was taken, it is left alone for 30 seconds. Each further time that doubles, up to 30 minutes. If all goes well, the pause halves again.

This is what keeps it from fighting with an app. There is no guess about how much an app "should" need.

### Making room

Something is a heavy task when it has grown by 512 MB without a quiet minute in between. That covers apps, virtual machines and Nix builds. If less than half of the memory is available by then, hidden apps give up a third every 5 seconds, without waiting to be hidden long enough. The heavy task itself is never squeezed.

A full-screen app gets the same below 60 %, and `make-room` asks for it by hand.

### Keeping its hands off

If programs already wait for memory more than 5 % of the time, or swap is nearly full, it does nothing: the kernel is on it, and more pressure would only hurt. If memory is nearly gone, it tells you which app holds the most. It never closes anything.

### Huge pages

The kernel can back memory with 2 MB pages, which is faster but wastes room when little of a page is used. It may split the empty ones when memory is short, but at the default setting nothing ever counts as empty enough. The module sets `max_ptes_none` to 409 of 512, so a page that is 80 % empty can be split.

## ram-recorder: writing down what happens

[`tools/ram-recorder.c`](../tools/ram-recorder.c) uses `fanotify` to see which files are opened, and `cachestat` to see how much of each was already in memory. Four seconds later it looks again; what was added came from the drive.

It keeps its notes in memory and writes them after 3 minutes, every 10 minutes, and when it stops. It has a 64 MB limit and only the few capabilities it needs.

`/var/log/ram/files-DATE-BOOT.tsv` has a line for each program and file:

```
program  opens  cold  at boot  size KB  read KB  first s  path
```

`/var/log/ram/samples-DATE.tsv` has the whole system every 10 seconds and each app every minute.

## The list: what to load, and when

[`tools/ram-core-learn.sh`](../tools/ram-core-learn.sh) turns the recordings into a list, about 200 seconds after every start.

**A file counts** if it was opened in the first two minutes of the last start, or of two of the last five. Whether it had to be read doesn't matter. That is important: once the core works, nothing has to be read any more, and a list based on reading would empty itself.

**Each file gets a step:**

| Step | Meaning |
|---|---|
| 0 | opened before the recorder was running; `ram-core` notes these itself |
| 1 to 99 | needed before you log in, in steps of 4 seconds |
| 100 and up | needed after that |

When you logged in comes from the system log. If it isn't there, a pause of 6 seconds without new files counts as the login screen waiting for you.

**After an update** a file has a new path, because Nix puts the hash and version in it. The list looks for the same name in the current system and uses that if the file exists there. Versions like `0.2.53-nightly.10` or `0-unstable-2026-12-01` count as versions too.

Within a step, the files are sorted by where they lie on the drive (`FIEMAP`). That happens while learning, not during the start, because finding out where a file lies means reading too.

## ram-core: loading it

[`tools/ram-core.c`](../tools/ram-core.c) is started more than once in every start.

### Early, in the initrd

`ram-core-early` starts the moment the real root and the Nix store are mounted. On the test laptop that is 4.6 seconds after the kernel, where a normal service would have started at 15.4.

The initrd ends a few seconds later, and systemd then stops what ran in it. The service is marked to survive that (`IgnoreOnIsolate`, `SurviveFinalKillSignal`), and it opens the root folder once and finds every file from there, because the paths change underneath it.

For 25 seconds it also writes down which files others open. This covers the part before the recorder is there. It includes the switch to the real system, which took 5 seconds of small reads and now takes about 1.

### The rest

`ram-core` waits until no program has been waiting for the drive for 2 seconds (`/proc/pressure/io`), and 40 seconds at most. Then it loads the whole list. What is in memory already costs next to nothing.

### Where the memory counts

A page belongs to the cgroup that read it first. The core runs in its own `core.slice` with `memory.low` set to 1 GB, and the pages stay with it after the program is done. What isn't used is not reserved: others can have it.

## Favorites

`ram-favorites` does the same for apps you name, but it waits for 4.5 quiet seconds, so the rest goes first, and it uses the idle I/O class.

Its list holds the files those programs opened, from the last recording in which the app was properly used: at least half as many files as in the fullest of the last five. Without that rule, an app that was still opening while the list was made would lose most of its files.

Favorites are **not protected**. They are ordinary file memory, and give way when somebody needs the room.

## Packing

With `ramCore.pack = true`, the files on the lists are rewritten with `btrfs filesystem defragment -czstd -L 9`.

Why: btrfs with plain `compress` gives up on a file if its beginning doesn't shrink. On the test laptop about a third of what starting up needs was stored uncompressed, including most of a 312 MB program. Less to read is what makes a slow drive fast. The mount option `compress-force` avoids it for new files.

**Before you switch it on:**

- It writes to files in the Nix store. Their contents stay the same, and Nix's own check (`nix-store --verify-path`) passed for every package it touched on the test laptop. But the store is meant to be read-only, so this is your decision.
- The store is made writable for this one service only.
- Files that are shared with btrfs snapshots get their own copy, which takes extra space.
- It is skipped on battery, if the power supply is called `AC`.
- Going back to an older system doesn't undo it.

## When something goes wrong

- **No list, or a broken one:** nothing is loaded early, and everything starts as before.
- **A file is gone:** it is skipped.
- **A recording was cut short:** a list with fewer than 50 files doesn't replace the one you have.
- **ram-tender stops:** it takes its protection back first. The kernel manages memory as usual.
- **Switching it off:** remove the module. `/var/lib/ram-core` and `/var/log/ram` can then be deleted.
