# Timeline

How this came to be. It grew inside a private NixOS configuration; the times are those of its commits there. The first commit here starts from the finished version.

## 22 December 2026

| Time | What happened |
|---|---|
| 11:37 | The NixOS configuration it grew in begins, on an SSD in a USB enclosure |
| 22:04 | **ram-tender**: protects the app in use, squeezes hidden ones into zram. `make-room` for big programs. It replaces a service based on DAMON |
| 23:03 | **ram-recorder** and `ram report`: which files had to come from the drive, and for whom |
| 23:44 | Room for *any* heavy task, not only games: whatever grows fast, virtual machines and builds too. `ram why` and the memory panel |

## 23 December 2026

| Time | What happened |
|---|---|
| 00:02 | Squeezes less on battery |
| 00:24 | Reading a whole browser into memory at every start is removed: 500 MB, for a browser that was hardly used |
| 00:39 | **ram-core**, first version: loads a learned list at every start. Also the discovery that btrfs had left a third of those files uncompressed. *Login screen: 29.9 s, from 32.6 to 35.2* |
| 10:32 | It starts in the initrd, about 11 seconds earlier. *21.2 to 22.1 s* |
| Morning | The list grows to 1.3 GB and the login screen gets slower. *30.5 s* |
| 12:14 | Only what opened before the recorder counts as urgent |
| 12:16 | **launch-time**: how long until an app's window is there |
| 13:35 | **Favorites**, and the system log decides what was needed before logging in |
| 13:49 | The first start with all of it. *Login screen: 20.7 s. A browser opens in 4.0 s instead of 15.7* |
| Afternoon | Published here |

## 24 December 2026

| Time | What happened |
|---|---|
| 01:25 | A program running inside kitty has a memory group of its own, so it was not protected while its window was in front. Now it counts with the window it runs in |
| 01:35 | Favorites didn't follow an update from `nightly.9` to `nightly.10`, and the old version was made ready instead. Now they do |

## Next

- Learning the favorites from use, instead of naming them yourself.
- Three modes, from "use every bit of it" to "leave it alone".
- Trying real heavy tasks: a game, a large build, a browser full of tabs.
