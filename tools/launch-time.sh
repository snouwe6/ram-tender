#!/usr/bin/env bash
# How long until an app's window is there, and how much of it came from the drive.
#   launch-time firefox    (a name from the app menu, or a command)
# An app that is already running only opens another window: close it first.
[ $# -ge 1 ] || { echo "usage: launch-time APP"; exit 2; }
app=$1; shift
command=("$app" "$@")
for dir in "$HOME/.local/share/applications" /run/current-system/sw/share/applications; do
  if [ -f "$dir/$app.desktop" ]; then
    line=$(grep -m1 '^Exec=' "$dir/$app.desktop" | cut -d= -f2- | sed 's/ *%[a-zA-Z]//g')
    read -ra command <<<"$line"; command+=("$@"); break
  fi
done
command -v "${command[0]}" >/dev/null || { echo "I don't know an app called $app."; exit 1; }
if pgrep -ix "$app" >/dev/null; then echo "Note: $app is already running, so this isn't a fresh launch."; fi

disk=$(readlink -f "$(findmnt -no SOURCE -T /nix/store | head -1 | sed 's/\[.*//')")
drive() { awk '{print int($3 / 2048)}' "/sys/class/block/${disk##*/}/stat"; }
exec 3< <(exec timeout 90 umbriel subscribe windows)
events=$!
trap 'kill $events 2>/dev/null' EXIT
read -r -u 3 first || { echo "Umbriel doesn't answer."; exit 1; }
known=$(jq -c '[.data[].id]' <<<"$first")
before=$(drive) start=$EPOCHREALTIME
setsid -f "${command[@]}" >/dev/null 2>&1 </dev/null
while read -r -u 3 line; do
  now=$EPOCHREALTIME
  new=$(jq -r --argjson known "$known" '[.data[] | select(.id as $i | $known | index($i) | not)][0].app_id // empty' <<<"$line")
  [ -n "$new" ] || continue
  awk -v a="$start" -v b="$now" -v mb=$(($(drive) - before)) -v w="$new" 'BEGIN {printf "%s: window after %.1f s, %d MB read from the drive\n", w, b-a, mb}'
  exit 0
done
echo "No new window within 90 s."; exit 1
