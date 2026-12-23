# Tests for the 1 GB core: what goes on the list (tools/ram-core-learn.sh) and
# getting it into memory (tools/ram-core.c). Needs no admin rights:
#   bash tests/ram-core.sh PATH-TO-ram-core PATH-TO-ram-core-learn
load=$1 learn=$2 bad=0
export CLOSURE="" EARLY=/nonexistent OLD=/nonexistent LOGINS=/dev/null # nothing from this computer
T=$(mktemp -d "${TMPDIR:-/tmp}/ram-core.XXXX"); trap 'rm -rf "$T"' EXIT
# Files on a file system that lives in memory (a build sandbox) can't be pushed out of it.
case $(stat -f -c %T "$T") in tmpfs|ramfs) stays=1 ;; *) stays= ;; esac
evicted() { if [ "$stays" ]; then echo "skip  $1: these files live in memory"; else is "$@"; fi; }
is() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: wanted '$3', got '$2'"; bad=1; fi; }

# ── What to load ──
store=$T/store logs=$T/logs; mkdir -p "$store" "$logs"
for f in login shell app once gone huge; do head -c 40000 /dev/urandom >"$store/$f"; done; rm "$store/gone"
row() { printf '%s\t%s\t0\t%s\t%s\t%s\t%s\t%s\n' "$@"; } # program opens at-boot KB read first path
{ echo "# program"; row greeter 1 1 100 100 9 "$store/login"; row zsh 3 3 100 0 31 "$store/shell"
  row vmtouch 1 1 100 100 40 "$store/once"; row app 1 0 100 100 900 "$store/app"; row greeter 1 1 100 100 8 "$store/gone"
  row doc 1 1 100 100 9 "(yours)"; row big 1 1 9000 9000 50 "$store/huge"; } >"$logs/files-2026-01-02-bbbb.tsv"
{ row greeter 1 1 100 100 7 "$store/login"; } >"$logs/files-2026-01-01-aaaa.tsv"
touch -d yesterday "$logs/files-2026-01-01-aaaa.tsv" # an earlier start
out=$(STORE=$store LIMIT_MB=5 bash -euo pipefail "$learn" "$logs")
is "a file needed at startup is on the list" "$(grep -c "$store/login$" <<<"$out")" 1
is "also when it was already in memory (nothing read)" "$(grep -c "$store/shell$" <<<"$out")" 1
is "what the login screen needs comes first" "$(head -1 <<<"$out" | cut -f2)" "$store/login"
is "only opened long after startup: not listed" "$(grep -c "$store/app$" <<<"$out")" 0
is "read by a preloader, not needed by anyone: not listed" "$(grep -c "$store/once$" <<<"$out")" 0
is "a file that is gone is not listed" "$(grep -c "$store/gone$" <<<"$out")" 0
is "your own files are never listed" "$(grep -c yours <<<"$out")" 0
is "over the limit: left out" "$(grep -c "$store/huge$" <<<"$out")" 0
mkdir -p "$store/aaaa-mesa-26.3-lib/lib" "$store/bbbb-mesa-26.4-lib/lib"; echo x >"$store/bbbb-mesa-26.4-lib/lib/gl.so"
row greeter 1 1 1 1 9 "$store/aaaa-mesa-26.3-lib/lib/gl.so" >>"$logs/files-2026-01-02-bbbb.tsv"
is "after an update, the new version takes the old one's place" \
  "$(STORE=$store CLOSURE="$store/bbbb-mesa-26.4-lib" bash -euo pipefail "$learn" "$logs" | grep -c "bbbb-mesa-26.4-lib/lib/gl.so$")" 1
# Version numbers come in many shapes. The parts of a package (-lib, -bin) are no version.
follows() { # old new
  rm -rf "$T/v"; mkdir -p "$T/v/aaaa-$1" "$T/v/bbbb-$2" "$T/vlogs"; echo old >"$T/v/aaaa-$1/f"; echo new >"$T/v/bbbb-$2/f"
  row greeter 1 1 1 1 9 "$T/v/aaaa-$1/f" >"$T/vlogs/files-2026-01-02-bbbb.tsv"
  STORE=$T/v CLOSURE="$T/v/bbbb-$2" bash -euo pipefail "$learn" "$T/vlogs" | cut -f2
}
is "a nightly follows the next nightly" "$(follows browser-0.2.53-nightly.9 browser-0.2.53-nightly.10)" "$T/v/bbbb-browser-0.2.53-nightly.10/f"
is "a date follows the next date" "$(follows tool-0-unstable-2026-11-30 tool-0-unstable-2026-12-01)" "$T/v/bbbb-tool-0-unstable-2026-12-01/f"
is "but one part never becomes another" "$(follows mesa-26.3-lib mesa-26.4-bin)" "$T/v/aaaa-mesa-26.3-lib/f"

# Nothing new opened for a while: that is the login screen waiting for you.
two=$T/two; mkdir -p "$two"
{ row a 1 1 10 0 18 "$store/login"; row b 1 1 10 0 22 "$store/shell"; row c 1 1 10 0 50 "$store/app"; } >"$two/files-2026-01-03-cccc.tsv"
printf '%s\t%s\n' 5 "$store/once" 17 "$store/login" 6 "$store/gone" 21 "$store/shell" 24 "$store/app" >"$T/early"
out=$(STORE=$store EARLY=$T/early bash -euo pipefail "$learn" "$two")
step() { awk -F'\t' -v f="$store/$1" '$2==f{print $1}' <<<"$out"; }
is "opened before the recorder was there: first of all" "$(step once) $(step login)" "0 0"
is "noted, but the recorder was there by then: its own step" "$(step shell) $(step app)" "2 109"
is "needed before the login screen waits: early" "$([ "$(step shell)" -gt 0 ] && [ "$(step shell)" -lt 100 ] && echo yes)" yes
is "needed after logging in: the rest" "$([ "$(step app)" -ge 100 ] && echo yes)" yes
printf '%s\n' "$out" >"$T/old"
out=$(STORE=$store EARLY=$T/none OLD=$T/old bash -euo pipefail "$learn" "$two")
is "no early notes this time: the old ones stay" "$(step once)" 0
# Somebody who logs in at once leaves no pause: the log knows when it was.
quick=$T/quick; mkdir -p "$quick"
{ row a 1 1 10 0 18 "$store/login"; row b 1 1 10 0 20 "$store/shell"; row c 1 1 10 0 22 "$store/app"; } >"$quick/files-2026-01-03-cccc.tsv"
printf 'cccc\t21.4\n' >"$T/logins"
out=$(STORE=$store LOGINS=$T/logins bash -euo pipefail "$learn" "$quick")
is "logged in at once: before and after are still apart" "$([ "$(step shell)" -lt 100 ] && [ "$(step app)" -ge 100 ] && echo yes)" yes
is "no recordings yet: an empty list, no error" "$(STORE=$store bash -euo pipefail "$learn" "$T/none"; echo $?)" 0

# ── Loading it ──
printf '1\t%s\n0\t%s\n0\t%s\n' "$store/shell" "$store/login" "$store/gone" >"$T/list"; sync "$store"/*
"$load" evict "$T/list" >/dev/null
evicted "after evicting, nothing is in memory" "$("$load" held "$T/list")" "0 of 78 KB"
said=$("$load" rest "$T/list"); is "a missing file doesn't stop it" "$?" 0
is "afterwards everything is in memory" "$("$load" held "$T/list")" "78 of 78 KB"
is "it says how much it did" "$(grep -cE '^2 files, 0 MB in [0-9.]+ s$' <<<"$said")" 1
is "no list yet: fine" "$("$load" rest "$T/nothing" >/dev/null; echo $?)" 0

# ── Favorites: what they open, whenever that was ──
fav=$T/fav; mkdir -p "$fav"
{ row Browser-core 1 0 40 40 900 "$store/app"; row browser 1 0 40 40 901 "$store/shell"; row zsh 1 0 40 40 902 "$store/login"; } >"$fav/files-2026-01-05-eeee.tsv"
{ row browser 1 0 40 40 900 "$store/once"; } >"$fav/files-2026-01-04-dddd.tsv"; touch -d yesterday "$fav/files-2026-01-04-dddd.tsv"
printf '1\t%s\n' "$store/shell" >"$T/main"
out=$(STORE=$store MAIN=$T/main FAVORITES="nothere browser" bash -euo pipefail "$learn" "$fav")
is "a favorite's files are listed, by any of its programs" "$(grep -c "$store/app$" <<<"$out")" 1
is "not what the core has already" "$(grep -c "$store/shell$" <<<"$out")" 0
is "nor what other programs open" "$(grep -c "$store/login$" <<<"$out")" 0
is "only the last time it was used counts" "$(grep -c "$store/once$" <<<"$out")" 0
{ row browser 1 0 40 40 3 "$store/login"; } >"$fav/files-2026-01-06-ffff.tsv"; touch -d tomorrow "$fav/files-2026-01-06-ffff.tsv"
{ row browser 1 0 40 40 3 "$store/app"; row browser 1 0 40 40 3 "$store/shell"; row browser 1 0 40 40 3 "$store/login"; } >"$fav/files-2026-01-05-eeee.tsv"
is "still opening while the list is made: the full one before counts" \
  "$(STORE=$store MAIN=/dev/null FAVORITES="browser" bash -euo pipefail "$learn" "$fav" | wc -l)" 3
for i in $(seq 9); do row browser 1 0 40 40 3 "$store/app" >"$fav/files-2025-01-0$i-old$i.tsv"; done; touch -d "last year" "$fav"/files-2025*
is "many recordings: only the last five are looked at, no error" \
  "$(STORE=$store MAIN=/dev/null FAVORITES="browser" bash -euo pipefail "$learn" "$fav" | wc -l; echo "${PIPESTATUS[0]}")" "3
0"
mkdir -p "$T/bin"; printf '#!/bin/sh\nexit 1\n' >"$T/bin/nix-store"; chmod +x "$T/bin/nix-store"
is "nix can't say what is installed: carry on without" \
  "$(unset CLOSURE; PATH=$T/bin:$PATH STORE=$store MAIN=/dev/null FAVORITES="browser" bash -euo pipefail "$learn" "$fav" | wc -l)" 3
is "never used favorites: an empty list, no error" "$(STORE=$store MAIN=$T/main FAVORITES="nothere" bash -euo pipefail "$learn" "$fav"; echo $?)" 0

# ── In two parts, and from another root ──
printf '0\t%s\n100\t%s\n' "$store/shell" "$store/login" >"$T/list"; "$load" evict "$T/list" >/dev/null
mkdir -p "$T/root"; ln -s "$T/store" "$T/root/store"
printf '0\t/store/shell\n100\t/store/login\n' >"$T/root/rooted"
"$load" early "$T/root" /rooted "" >/dev/null
evicted "early: only what the login screen needs" "$("$load" held "$T/list")" "39 of 78 KB"
"$load" rest "$T/list" >/dev/null
is "then the rest" "$("$load" held "$T/list")" "78 of 78 KB"
is "order: keeps every file, steps in order" "$("$load" order "$T/list" | cut -f1 | tr '\n' ' ')" "0 100 "
exit $bad
