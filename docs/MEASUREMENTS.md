# Measurements

One laptop, December 2026: Intel i7-1255U, 16 GB DDR5, NixOS unstable with a CachyOS 7.4 kernel, btrfs with zstd on an SSD in a USB enclosure running at 480 Mbit/s. Most numbers are single runs, so read them as "about".

## The drive

| | |
|---|---|
| One missing 4 KB piece of a program | 0.8 ms (median), 14 ms (slowest 1 %) |
| Large reads | about 40 MB/s over the cable, more after decompression |

## Ways to load many files

420 program files, 695 MB, nothing in memory beforehand:

| | Time | Program files per second |
|---|---|---|
| One after the other | 16.9 s | 41 MB |
| In the order they lie on the drive | 15.7 s | 44 MB |
| 8 at once | 12.1 s | 57 MB |
| 16 at once | 12.0 s | 58 MB |
| 32 at once | 11.9 s | 58 MB |
| One compressed pack (zstd level 15) | 5.4 s | 130 MB |

The pack won, and nearly became the design: one image, read at once and thrown away after starting. But it won because it was *smaller*: 215 MB, against 457 MB read for the same files in place. About a third of what starting up needs wasn't compressed on the drive at all. Compressing them where they lie gives much of the same gain for every program, all day, with nothing to throw away.

## Starting up

From the kernel to the start of the login screen's program. The firmware and boot menu, 17 to 20 seconds, are not included.

| Version | Loaded before the login screen | Login screen |
|---|---|---|
| Without the core (three starts) | nothing | 35.2, 33.2, 32.6 s |
| The core as a normal service, from 15.4 s | competed with it | 29.9 s |
| Started in the initrd, from 4.6 s (two starts) | 833 MB | 22.1, 21.2 s |
| The same, with a list that had grown (two starts) | 1,306 MB | 30.5, 30.6 s |
| Only what is needed before logging in | 551 MB | **20.7 s** |

## Opening an app

A Chromium-based browser, the first launch one to two minutes after a start, timed with `launch-time` until its window was there:

| | Time | Read from the drive |
|---|---|---|
| Without favorites | 15.7 s | 390 MB |
| With favorites | **4.0 s** | 56 MB |

One run each.

## Compressing memory

4 KB pages from a browser:

| | Shrinks by | Time to open a page |
|---|---|---|
| lz4 | 3.1× | 0.7 µs |
| zstd level 1 | 4.8× | 3.7 µs |
| zstd level 3 | 4.8× | 3.7 µs |

zstd was chosen: opening a page takes about 200 times less than reading one from this drive, so the better ratio wins. The page came from a synthetic test page, but the running system came to 4.8× as well. A trained dictionary made it worse, and larger units took much longer to open for little gain.

## In a virtual machine

From several runs of the tests, 2.5 GB of RAM, three stand-in apps of about 300 MB:

| App | Afterwards |
|---|---|
| In use | 298 MB, untouched |
| Hidden and idle | from 305 to between 26 and 47 MB |
| Hidden but busy | 300 to 302 MB, left alone |

And with a core of 200 MB when memory ran short: 180 to 200 MB stayed, while of 200 MB of other files only 0 to 75 did.

## What went wrong

- **More isn't better.** The first versions noted every file opened in the first 25 seconds. As starts got faster, that came to include the desktop and apps. The list grew to 1.3 GB, and the login screen became 9 seconds slower.
- **Waiting too long to learn.** The list was written 6 minutes after starting. Short sessions never fixed it. Now it is 200 seconds.
- **Guessing when you log in.** A pause of 6 seconds was supposed to mean "waiting at the login screen". Somebody who types quickly leaves no such pause. Now the system log decides.
- **A service that was stricter than its tests.** The script passed its tests and failed as a service, because only the service ran with `pipefail`. The tests are strict now, and a VM test runs the real service.
- **Preloading by hand.** Before this, the whole browser was read at every start with `vmtouch`: 500 MB that competed with the login screen, for a browser that was hardly used.
