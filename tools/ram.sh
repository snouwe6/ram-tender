# ram report    what was read from the drive and who holds the memory
# ram now       a line about this moment
# ram why       what is held, for which app, and what ram-tender did about it
logs=/var/log/ram
now() {
  awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} /^MemFree/{f=$2} /^AnonPages/{p=$2} /^GPUActive/{g=$2}
    END{printf "In use by programs %.1f GB, ready to give back %.1f GB, free %.1f GB, of %.1f GB\n", (t-a)/1048576, (a-f)/1048576, f/1048576, t/1048576}' /proc/meminfo
  awk '{if ($1) printf "Squeezed: %.0f MB of app memory kept in %.0f MB\n", $1/1048576, $3/1048576}' /sys/block/zram0/mm_stat
}
why() {
  now
  notes="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ram-tender"
  if [ ! -r "$notes/state" ]; then echo; echo "ram-tender isn't running, so nobody is looking after it: systemctl --user start ram-tender"; exit 1; fi
  room=$(awk -F'\t' '$1=="room"{print $2}' "$notes/state")
  if [ -n "$room" ]; then echo; echo "Making room right now for: $room"; fi
  if grep -q '^battery.1' "$notes/state"; then echo "On battery: squeezing less, to save power."; fi
  printf '\n%-26s %8s %9s   %s\n' "App" "in RAM" "squeezed" "why"
  awk -F'\t' '$1=="app"{printf "%08d|%-26.26s %5d MB %6d MB   %s\n", $3+$4, $2, $3, $4, $5}' "$notes/state" | sort -rn | cut -d'|' -f2-
  awk '/^MemTotal/{t=$2} /^MemFree/{f=$2} /^MemAvailable/{a=$2} /^Shmem:/{s=$2} /^Slab/{b=$2} /^KernelStack/{k=$2} /^PageTables/{p=$2} /^GPUActive/{g=$2}
    END{printf "\nAlso in RAM\n  %5.1f GB  files read before, kept because the drive is slow. Given back at once when needed.\n  %5.1f GB  graphics\n  %5.1f GB  the kernel itself\n  %5.1f GB  shared between programs, and files in /tmp\n", (a-f)/1048576, g/1048576, (b+k+p)/1048576, s/1048576}' /proc/meminfo
  printf '\nLast decisions\n'
  { cat "$notes/log.old" "$notes/log" 2>/dev/null || true; } | tail -12 | sed 's/^/  /'
}
report() {
  now
  mapfile -t files < <(find "$logs" -name 'files-*.tsv' 2>/dev/null)
  mapfile -t samples < <(find "$logs" -name 'samples-*.tsv' 2>/dev/null)
  if [ ${#samples[@]} = 0 ]; then echo "Nothing recorded yet. The first numbers come after about three minutes."; exit; fi
  sort -t$'\t' -k2,2n "${samples[@]}" | awk -F'\t' '
    $1=="all" {n++; if ($2-last<60) t+=$2-last; last=$2; if (!lo || $5<lo) lo=$5; sum+=$5
      if ($3>=before && r!="") {read+=$13-r; mem+=$15-m; io+=$16-i} else {read+=$13; mem+=$15; io+=$16; starts++}
      before=$3; r=$13; m=$15; i=$16}
    END {printf "\nRecorded %.1f hours over %d starts\n", t/3600, starts
      printf "Available memory: %.1f GB on average, %.1f GB at the lowest\n", sum/n/1024, lo/1024
      printf "Read from the drive: %.1f GB. Programs waited %.0f s for the drive and %.1f s for memory\n", read/1024, io/1000, mem/1000}'
  printf '\nMemory by app (GB)     average   highest  squeezed  its files\n'
  cat "${samples[@]}" | awk -F'\t' '$1=="app" {name=$4; gsub(/\\x2d/,"-",name); sub(/^app-(umbriel-)?/,"",name); sub(/[@-][0-9a-f-]*\.(scope|service)$/,"",name); sub(/\.(scope|service)$/,"",name); if (name ~ /^[0-9-]*$/) name="terminal"
      k=$2 SUBSEP name; a[k]+=$5; f[k]+=$6; s[k]+=$7}
    END {for (k in a) {split(k,p,SUBSEP); n[p[2]]++; at[p[2]]+=a[k]; ft[p[2]]+=f[k]; st[p[2]]+=s[k]; if (a[k]>hi[p[2]]) hi[p[2]]=a[k]}
      for (x in n) printf "%-22.22s|%7.2f %9.2f %9.2f %10.2f\n", x, at[x]/n[x]/1024, hi[x]/1024, st[x]/n[x]/1024, ft[x]/n[x]/1024}' | sort -t '|' -rnk2,2 | tr -d '|' | head -12
  if [ ${#files[@]} = 0 ]; then return; fi
  printf '\nWho had to wait for the drive    read MB   files\n'
  cat "${files[@]}" | awk -F'\t' '!/^#/ && $6 {r[$1]+=$6; c[$1]++} END {for (p in r) printf "%-32.32s|%7.0f %7d\n", p, r[p]/1024, c[p]}' | sort -t '|' -rnk2,2 | tr -d '|' | head -12
  printf '\nBiggest files read from the drive   MB\n'
  cat "${files[@]}" | awk -F'\t' '!/^#/ && $6 {r[$8]+=$6} END {for (p in r) printf "%7.0f  %s\n", r[p]/1024, p}' | sort -rn | head -12 | sed -E 's#/nix/store/[a-z0-9]{32}-##'
  cat "${files[@]}" | awk -F'\t' '!/^#/ && $4 {n++; r+=$6; s[$8]=$5} END {for (p in s) t+=s[p]; printf "\nIn the first two minutes after starting: %d files opened, %.0f MB in all, %.0f MB read from the drive\n", n, t/1024, r/1024}'
}
case "${1:-now}" in
  now) now ;;
  report) report ;;
  why) why ;;
  *) echo "usage: ram [now | why | report]" >&2; exit 2 ;;
esac
